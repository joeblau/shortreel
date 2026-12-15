import Foundation

struct PhoneRunMetrics: Codable, Equatable, Sendable {
    var inspectionCalls = 0
    var classificationCalls = 0
    var locationCalls = 0
    var modelSeconds: Double = 0
    var reusedObservations = 0
    var localPlaybackSamples = 0
    var firstInputSeconds: Double? = nil
    var firstVerifiedInputSeconds: Double? = nil
    var firstAcceptedVideoSeconds: Double? = nil
    var completedWatches = 0
    var elapsedSeconds: Double = 0

    // Optional for journals written before per-turn measurements were available.
    var localDecisions: Int?
    var staleDecisions: Int?
    var recoveryCount: Int?
    var inputCount: Int?
    var captureSeconds: Double?
    var evidenceSeconds: Double?
    var dispatchSeconds: Double?
    var verifiedInputSeconds: [Double]?

    var visionCalls: Int { inspectionCalls + classificationCalls + locationCalls }
}

struct PhoneGroundedInput: Codable, Equatable, Sendable {
    let branch: String
    let x: Double
    let y: Double
    var endX: Double? = nil
    var endY: Double? = nil

    func decision(for command: PhoneTransactionPlan.Command) throws -> PhoneVisionDecision {
        guard [x, y].allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              [endX, endY].compactMap({ $0 }).allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw PhoneTransactionError.invalidLocation
        }
        let action: PhonePromptAction
        switch command.kind {
        case .tap: action = .tap(x, y)
        case .doubleTap: action = .doubleTap(x, y)
        case .longPress: action = .longPress(x, y, seconds: command.seconds)
        case .drag:
            guard let endX, let endY else { throw PhoneTransactionError.invalidLocation }
            action = .drag(x, y, endX, endY)
        default: throw PhoneTransactionError.invalidLocation
        }
        guard command.kind == .drag || (endX == nil && endY == nil) else { throw PhoneTransactionError.invalidLocation }
        return try PhoneVisionDecision.action(action, reason: "Located with the screen decision.").validated()
    }
}

/// A decision is scoped to the screenshot and question that produced it, never a cross-frame cache.
struct PhoneSemanticDecision: Codable, Equatable, Sendable {
    let frameID: UUID
    let question: PhoneTransactionQuestion
    let answer: PhoneTransactionAnswer

    func answer(for request: PhoneTransactionQuestion, frameID: UUID) -> PhoneTransactionAnswer? {
        guard self.frameID == frameID, question.id == request.id, question.question == request.question,
              question.expectedText == request.expectedText,
              request.options.allSatisfy({ question.options.contains($0) }) else { return nil }
        // A runtime guard may remove a candidate after inspection. Do not reinterpret a rejected choice.
        guard answer.selected.map({ selected in request.options.contains { $0.id == selected } }) ?? true else {
            return .init(selected: nil, evidence: answer.evidence)
        }
        return answer
    }
}

extension PhoneTransactionQuestion {
    init(_ row: SemanticIfRow) {
        let evidence: String
        if case .string(let text) = row.state { evidence = text } else { evidence = row.state.pythonDumped }
        self.init(id: row.id, evidence: evidence,
                  options: row.options.map { .init(id: $0.id, description: $0.description) }, question: row.question)
    }

    static func branch(phase: String, state: PhoneTransactionPlan.State, evidence: String) -> Self {
        let inputs = Dictionary(uniqueKeysWithValues: state.branches.compactMap { branch in
            branch.command.flatMap { $0.needsLocation ? (branch.id, $0) : nil }
        })
        var result: Self
        if let check = state.check,
           let question = PhoneWatchChecks.question(id: "\(phase).\(state.id)", check: check,
               evidence: evidence, video: nil, includeAllOptions: true) { result = question }
        else { result = .init(id: "\(phase).\(state.id)", evidence: evidence,
            options: state.branches.map { .init(id: $0.id, description: $0.condition) }
                + [.init(id: "unknown", description: "None of the listed conditions is clearly supported by the current evidence.")],
            question: state.question ?? "Which condition is clearly supported by the current screen evidence?") }
        result.inputs = inputs.isEmpty ? nil : inputs
        if state.check == .popularVideo {
            result.evidence += " Read the HEART icon count in the full-screen player as Heart count: <number> in screen.evidence. Above 10,000 qualifies; for 10,000 or below locate below; for unreadable locate threshold-unreadable; ads, LIVE or profiles use opened-account-or-ad."
        }
        return result
    }

    static func verification(phase: String, state: PhoneTransactionPlan.State,
                             branch: PhoneTransactionPlan.Branch, evidence: String, watching: Bool) -> Self {
        let comparesItem = branch.command?.kind == .swipe && (phase == "consume" || phase == "advance")
        let declared = branch.expectedVideo != nil || branch.expectedKeyboard != nil || branch.expectedSignal != nil || branch.expectedTab != nil
        let check: PhoneTransactionPlan.State.Check? = watching && comparesItem ? .advance
            : watching && state.check == .playback && !declared ? .playback : nil
        if let check, let question = PhoneWatchChecks.question(id: "\(phase).\(state.id).verify", check: check,
            evidence: evidence, video: nil, includeAllOptions: true) { return question }
        var result = Self(id: "\(phase).\(state.id).verify", evidence: evidence,
            options: [.init(id: "confirmed", description: branch.expected),
                      .init(id: "pending", description: "The expected result is not yet visible, or is ambiguous."),
                      .init(id: "failed", description: "The input failed or an error or unexpected screen is visible.")])
        if phase == "search", let command = branch.command, command.kind == .typeText {
            result.expectedText = command.value
            result.question = "Read the actual search field on the current screenshot. Does it contain exactly the expectedText and satisfy the expected result? Transcribe only the field value in textReadback, never a suggestion, result, placeholder, or the requested text from history. Use null if unreadable; pending if incomplete or ambiguous."
        }
        return result
    }
}

/// Uses the selected vision provider, reusing a decision already returned with this same screenshot.
@MainActor
struct PhoneSemanticEvaluator: SemanticIfEvaluating {
    let frame: PhoneScreenFrame
    let observation: PhoneScreenObservation
    let request: @MainActor @Sendable (PhoneTransactionQuestion, PhoneScreenFrame) async throws -> PhoneTransactionAnswer

    func evaluate(_ row: SemanticIfRow) async throws -> SemanticIfResult {
        try Task.checkCancellation()
        let question = PhoneTransactionQuestion(row)
        let answer: PhoneTransactionAnswer
        if let cached = observation.semanticDecisions?.compactMap({ $0.answer(for: question, frameID: frame.id) }).first {
            answer = cached
        } else {
            answer = try await request(question, frame)
        }
        try Task.checkCancellation()
        guard answer.selected.map({ selected in question.options.contains { $0.id == selected } }) ?? true else {
            throw PhoneVisionError.invalidDecision("The model selected an option outside the current question.")
        }
        return .init(selected: answer.selected, evidence: answer.evidence,
                     promptHash: SemanticIfPrompt.digest(question.id + "\n" + question.evidence))
    }
}
