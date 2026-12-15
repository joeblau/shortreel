import Foundation

/// Owned by one phone. Keeps a warm streaming subprocess alive across observations
/// (and across tasks via ephemeral thread rotation on Codex) so consecutive actions
/// and tasks avoid cold CLI startup latency.
@MainActor
final class PhoneInteractionPlanner {
    private enum Backend: Sendable {
        case stream(CodexPhoneStream)
        case codex(CodexPhonePlanner.Prepared)
        case claude(ClaudePhonePlanner.Prepared)
    }

    private struct Identity: Equatable {
        let provider: PhoneVisionProvider
        let model: String
        let source: String
    }

    private let allowHome: Bool
    private let codex: CodexPhonePlanner.Configuration?
    private let claude: ClaudePhonePlanner.Configuration?
    private let maxCodexTurns: Int
    private let maxClaudeTurns: Int
    private let shouldStreamReasoning: @Sendable () -> Bool
    private let onReasoningDelta: (@Sendable (String) -> Void)?
    private let onReasoningEnd: (@Sendable () -> Void)?
    private var identity: Identity?
    private var startup: Task<Backend, Error>?
    private var pendingFrame: UUID?
    private var turns = 0
    private var needsThreadReset = false
    private var lastGoal: String?
    private var lastHistoryCount = 0
    private var legacyCodex = false

    init(allowHome: Bool,
         codex: CodexPhonePlanner.Configuration? = nil,
         claude: ClaudePhonePlanner.Configuration? = nil,
         maxCodexTurns: Int = 24,
         maxClaudeTurns: Int = 12,
         shouldStreamReasoning: @escaping @Sendable () -> Bool = { PhoneThoughtBuffer.isChainOfThoughtEnabled },
         onReasoningDelta: (@Sendable (String) -> Void)? = nil,
         onReasoningEnd: (@Sendable () -> Void)? = nil) {
        self.allowHome = allowHome
        self.codex = codex
        self.claude = claude
        self.maxCodexTurns = max(1, maxCodexTurns)
        self.maxClaudeTurns = max(1, maxClaudeTurns)
        self.shouldStreamReasoning = shouldStreamReasoning
        self.onReasoningDelta = onReasoningDelta
        self.onReasoningEnd = onReasoningEnd
    }

    func prepare(frame: PhoneScreenFrame, history: [PhoneVisionStep],
                 provider: PhoneVisionProvider, model: String) throws {
        try Task.checkCancellation()
        guard pendingFrame == nil else { throw PhoneVisionError.staleFrame }
        let key = Identity(provider: provider, model: model, source: frame.sourceID)
        if key != identity { close() }
        pendingFrame = frame.id
        guard startup == nil else { return }
        identity = key
        let prior = Array(history.suffix(1))
        let onThinking: (@Sendable (String) -> Void)? = onReasoningDelta.map { callback in
            let streamReasoning = shouldStreamReasoning
            return { @Sendable text in
                if streamReasoning() { callback(text) }
            }
        }
        startup = Task.detached(priority: .userInitiated) { [allowHome, claude, codex, legacyCodex, onThinking] () async throws -> Backend in
            switch provider {
            case .codex:
                if !legacyCodex {
                    let config = try codex ?? CodexPhonePlanner.configuration(model: model)
                    do {
                        return .stream(try await CodexPhoneStream.open(configuration: config, allowHome: allowHome))
                    } catch is CodexPhoneStream.Unsupported {
                        // Only fall back during startup, before sending any observation.
                        try Task.checkCancellation()
                    }
                }
                return .codex(try CodexPhonePlanner.prepareInteraction(frame: frame, history: prior,
                    allowHome: allowHome, model: model, override: codex))
            case .claude:
                return .claude(try ClaudePhonePlanner.prepareInteraction(allowHome: allowHome,
                    model: model, override: claude, onThinking: onThinking))
            case .uiTars, .onDevice:
                throw PhoneVisionError.unavailable("Choose Codex or Claude for app introspection.")
            }
        }
    }

    func decide(goal: String, snapshot: PhoneAppSnapshot, history: [PhoneVisionStep],
                provider: PhoneVisionProvider, model: String) async throws -> PhoneInteractionDecision {
        guard let startup, pendingFrame == snapshot.frame.id,
              identity == Identity(provider: provider, model: model, source: snapshot.frame.sourceID) else {
            throw PhoneVisionError.staleFrame
        }
        var backend = try await startup.value
        try Task.checkCancellation()
        guard pendingFrame == snapshot.frame.id else { throw PhoneVisionError.staleFrame }

        if needsThreadReset {
            needsThreadReset = false
            turns = 0
            lastGoal = nil
            lastHistoryCount = 0
            switch backend {
            case .stream(let stream):
                do {
                    try await stream.startNewThread()
                } catch {
                    // If the CLI doesn't support a second thread/start on the same process, reopen cleanly.
                    close()
                    try prepare(frame: snapshot.frame, history: history, provider: provider, model: model)
                    guard let reopened = self.startup else { throw PhoneVisionError.staleFrame }
                    backend = try await reopened.value
                }
            case .claude, .codex:
                close()
                try prepare(frame: snapshot.frame, history: history, provider: provider, model: model)
                guard let reopened = self.startup else { throw PhoneVisionError.staleFrame }
                backend = try await reopened.value
            }
        }

        try Task.checkCancellation()
        guard pendingFrame == snapshot.frame.id else { throw PhoneVisionError.staleFrame }

        var current = snapshot
        current.supportsDirectHome = allowHome
        let includeReasoning = shouldStreamReasoning()
        let warmTurn: Bool
        switch backend {
        case .stream, .claude: warmTurn = turns > 0
        case .codex: warmTurn = false
        }
        let goalUpdated = warmTurn && lastGoal != nil && lastGoal != goal
        let recentCount = max(0, history.count - lastHistoryCount)
        let prompt = PhoneInteractionDecision.prompt(
            goal: goal,
            snapshot: current,
            history: history,
            warmTurn: warmTurn,
            goalUpdated: goalUpdated,
            recentActionCount: recentCount,
            includeThought: includeReasoning
        )

        let data: Data
        do {
            switch backend {
            case .stream(let stream):
                data = try await stream.interaction(
                    prompt: prompt,
                    frame: current.frame,
                    history: [],
                    includeReasoning: includeReasoning,
                    onReasoningDelta: onReasoningDelta,
                    onReasoningEnd: onReasoningEnd
                )
            case .codex(let request):
                legacyCodex = true
                data = try await request.response(prompt: prompt)
            case .claude(let session):
                // Warm Claude stream already has prior screenshots in context; send only the current frame.
                data = try await session.interaction(prompt: prompt, frame: current.frame, history: [])
            }
        } catch {
            close()
            throw error
        }
        try Task.checkCancellation()
        guard pendingFrame == snapshot.frame.id else { throw PhoneVisionError.staleFrame }
        let decision = try PhoneInteractionDecision.decode(data, goal: goal, frame: current.frame, allowHome: allowHome)
        pendingFrame = nil
        lastGoal = goal
        // Only advance past commands already reported to the model. A proposal
        // becomes a confirmed input when it appears in the next turn's history.
        lastHistoryCount = history.count
        turns += 1
        // Bound context growth while preserving a warm process across observations.
        let limit = provider == .codex ? (legacyCodex ? 1 : maxCodexTurns) : maxClaudeTurns
        if turns >= limit {
            close()
        }
        return decision
    }

    /// Marks the end of a completed run while keeping a warm Codex app-server subprocess alive
    /// so the next prompt starts a new ephemeral thread immediately without cold process spawn.
    func resetForNewRun() {
        pendingFrame = nil
        lastGoal = nil
        lastHistoryCount = 0
        if identity?.provider == .codex && !legacyCodex && startup != nil {
            needsThreadReset = true
            turns = 0
        } else {
            close()
        }
    }

    func close() {
        startup?.cancel()
        startup = nil
        pendingFrame = nil
        identity = nil
        turns = 0
        needsThreadReset = false
        lastGoal = nil
        lastHistoryCount = 0
    }
}
