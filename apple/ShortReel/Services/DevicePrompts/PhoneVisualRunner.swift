import CoreGraphics
import Foundation
import ImageIO

@MainActor
final class PhoneVisualRunner {
    struct InteractiveInput {
        let perform: (PhonePromptAction) async throws -> Void
        let captureAfterInput: (Date, PhoneScreenFrame) async throws -> PhoneScreenFrame
    }

    struct Control {
        let route: @MainActor () -> PhoneControlRoute?
        var setActive: @MainActor (Bool) -> Void = { _ in }
        var watch: @MainActor (PhoneScreenFrame, @escaping @MainActor () -> Void) -> Void = { _, _ in }
        var unwatch: @MainActor () -> Void = {}
        var targetIsCurrent: @MainActor (PhoneScreenFrame, PhonePromptAction) -> Bool = { _, _ in true }
        var permitsMotion: @MainActor (PhoneScreenFrame, PhonePromptAction) -> Bool = { _, _ in false }
        var playerIsCurrent: (@MainActor (PhoneScreenFrame) -> Bool)?
    }

    @MainActor private final class FrameWatch {
        var invalidated = false
        var interrupt: (() -> Void)?
        func invalidate() {
            invalidated = true
            interrupt?()
        }
    }
    private struct ScreenChanged: Error {}
    private let control: Control?
    private let interactiveInput: InteractiveInput?
    private let prepareInteraction: ((PhoneScreenFrame, [PhoneVisionStep]) throws -> Void)?
    private let finishInteraction: (() -> Void)?
    private let endInteraction: () -> Void
    private let fastDirectLoop: Bool
    private let capture: (Date) async throws -> PhoneScreenFrame
    private let decide: (String, PhoneScreenFrame, [PhoneVisionStep]) async throws -> PhoneVisionDecision
    private let perform: (PhonePromptAction) async throws -> Void
    private let blockedReason: () -> String?
    private let maximumSteps: Int
    private let maximumDuration: TimeInterval
    private let inspect: ((PhoneScreenFrame) async throws -> PhoneScreenObservation)?
    private let observe: ((PhoneScreenFrame, String, [PhoneTransactionQuestion]) async throws -> PhoneScreenObservation)?
    private let semanticQuestions: ((WarmUpScript, WarmUpScript.StepID) -> [PhoneTransactionQuestion])?
    private let prepareCleanupAction: ((PhonePromptAction, PhoneScreenFrame) async throws -> PhonePromptAction)?
    private let validateSubmissionAction: (PhonePromptAction, PhoneScreenFrame, Bool) async throws -> Void
    private let readText: (PhoneScreenFrame, String) async -> PhonePlaybackTracker.Observation
    private let classifyAccount: ((PhoneScreenFrame, PhoneScreenObservation, WarmUpScript, String, Bool) async throws -> WarmUpAccountDecision?)?
    private let classifyFailure: ((PhoneScreenFrame, PhoneScreenObservation, WarmUpScript, WarmUpScript.StepID, String?) async throws -> WarmUpFailureDecision?)?
    private let stepBudget: ((WarmUpScript, WarmUpScript.StepID) -> WarmUpStepBudget?)?
    private let compile: ((String, WarmUpScript?, @escaping @MainActor (String) -> Void) async throws -> PhoneTransactionPlan)?
    private let classify: ((PhoneTransactionQuestion, PhoneScreenFrame) async throws -> PhoneTransactionAnswer)?
    private let recordDecision: ((SemanticIfCaptureRecord, Data) -> Void)?
    private let introspect: ((PhoneScreenFrame) async throws -> PhoneAppSnapshot)?
    private let isCurrent: ((PhoneAppSnapshot) async throws -> Bool)?
    private let interact: ((String, PhoneAppSnapshot, [PhoneVisionStep]) async throws -> PhoneInteractionDecision)?
    private var isRunning = false
    private var sessionDeadline: ContinuousClock.Instant?
    private var activeGoal: String?
    private var activeWatch: FrameWatch?
    private var dispatchStarting = false

    var canSteer: Bool { activeGoal != nil && !dispatchStarting }

    @discardableResult
    func steer(_ instruction: String) -> Bool {
        guard canSteer, let activeGoal,
              let revised = DevicePromptSession.revisedGoal(activeGoal, instruction: instruction) else { return false }
        self.activeGoal = revised
        activeWatch?.invalidate()
        return true
    }

    init(capture: @escaping (Date) async throws -> PhoneScreenFrame,
         decide: @escaping (String, PhoneScreenFrame, [PhoneVisionStep]) async throws -> PhoneVisionDecision,
         perform: @escaping (PhonePromptAction) async throws -> Void,
         blockedReason: @escaping () -> String?,
         maximumSteps: Int = 30,
         maximumDuration: TimeInterval = 300,
         inspect: ((PhoneScreenFrame) async throws -> PhoneScreenObservation)? = nil,
         observe: ((PhoneScreenFrame, String, [PhoneTransactionQuestion]) async throws -> PhoneScreenObservation)? = nil,
         semanticQuestions: ((WarmUpScript, WarmUpScript.StepID) -> [PhoneTransactionQuestion])? = nil,
         prepareCleanupAction: ((PhonePromptAction, PhoneScreenFrame) async throws -> PhonePromptAction)? = nil,
         readText: @escaping (PhoneScreenFrame, String) async -> PhonePlaybackTracker.Observation = {
             await PhonePlaybackTracker.read(frame: $0, platform: $1)
         },
         validateSubmissionAction: @escaping (PhonePromptAction, PhoneScreenFrame, Bool) async throws -> Void = {
             try await PhoneSubmissionGuard.validate(action: $0, frame: $1, isFinalSubmission: $2)
         },
         classifyAccount: ((PhoneScreenFrame, PhoneScreenObservation, WarmUpScript, String, Bool) async throws -> WarmUpAccountDecision?)? = nil,
         classifyFailure: ((PhoneScreenFrame, PhoneScreenObservation, WarmUpScript, WarmUpScript.StepID, String?) async throws -> WarmUpFailureDecision?)? = nil,
         stepBudget: ((WarmUpScript, WarmUpScript.StepID) -> WarmUpStepBudget?)? = nil,
         compile: ((String, WarmUpScript?, @escaping @MainActor (String) -> Void) async throws -> PhoneTransactionPlan)? = nil,
         classify: ((PhoneTransactionQuestion, PhoneScreenFrame) async throws -> PhoneTransactionAnswer)? = nil,
         recordDecision: ((SemanticIfCaptureRecord, Data) -> Void)? = nil,
         control: Control? = nil,
         interactiveInput: InteractiveInput? = nil,
         prepareInteraction: ((PhoneScreenFrame, [PhoneVisionStep]) throws -> Void)? = nil,
         finishInteraction: (() -> Void)? = nil,
         endInteraction: @escaping () -> Void = {},
         fastDirectLoop: Bool = false,
         introspect: ((PhoneScreenFrame) async throws -> PhoneAppSnapshot)? = nil,
         isCurrent: ((PhoneAppSnapshot) async throws -> Bool)? = nil,
         interact: ((String, PhoneAppSnapshot, [PhoneVisionStep]) async throws -> PhoneInteractionDecision)? = nil) {
        self.control = control
        self.interactiveInput = interactiveInput
        self.prepareInteraction = prepareInteraction
        self.finishInteraction = finishInteraction
        self.endInteraction = endInteraction
        self.fastDirectLoop = fastDirectLoop
        self.introspect = introspect
        self.isCurrent = isCurrent
        self.interact = interact
        self.compile = compile
        self.classify = classify
        self.recordDecision = recordDecision
        self.readText = readText
        self.capture = capture
        self.decide = decide
        self.perform = perform
        self.blockedReason = blockedReason
        self.maximumSteps = min(maximumSteps, 30)
        self.maximumDuration = min(maximumDuration, 300)
        self.inspect = inspect
        self.observe = observe
        self.semanticQuestions = semanticQuestions
        self.prepareCleanupAction = prepareCleanupAction
        self.validateSubmissionAction = validateSubmissionAction
        self.classifyAccount = classifyAccount
        self.classifyFailure = classifyFailure
        self.stepBudget = stepBudget
    }

    func testAppSwitcher(onProgress: @escaping @MainActor (String) -> Void,
                         onStep: @escaping (PhoneVisionStep) -> Void) async throws -> String {
        guard !isRunning, maximumDuration.isFinite, maximumDuration > 0, let inspect else {
            throw PhoneVisionError.unavailable("The App Switcher diagnostic is unavailable.")
        }
        isRunning = true
        defer { isRunning = false }
        let deadline = ContinuousClock.now + .seconds(maximumDuration)
        var after = Date()
        var source: String?
        var used = Set<UUID>()
        var opened = false
        for number in 1...2 {
            try checkAvailability(deadline: deadline)
            onProgress("Checking the phone’s screen…")
            let requestedAfter = after
            let frame = try await beforeDeadline(deadline) { [self] in try await capture(requestedAfter) }
            try validate(frame: frame, after: after, sourceID: source, usedIDs: used)
            source = frame.sourceID
            used.insert(frame.id)
            try checkAvailability(deadline: deadline)
            try checkFrameAge(frame)
            if opened {
                let observation = try await beforeDeadline(deadline) { try await inspect(frame) }
                try checkAvailability(deadline: deadline)
                try checkFrameAge(frame)
                guard observation.state == .appSwitcher, observation.appCardsVisible else {
                    throw PhoneVisionError.unavailable("App Switcher gesture was sent, but app preview cards were not verified. " + observation.summary)
                }
                return "App Switcher verified after the gesture. " + observation.evidence
            }
            let action: PhonePromptAction = .press(.appSwitcher)
            onStep(.init(id: UUID(), number: number, action: description(of: action),
                         detail: "Testing one swipe up from the bottom edge, holding before release; no apps will be dismissed.", capturedAt: frame.capturedAt, input: action))
            try checkAvailability(deadline: deadline)
            try await beforeDeadline(deadline) { [self] in try await perform(action) }
            after = Date()
            opened = action == .press(.appSwitcher)
        }
        throw PhoneVisionError.limitReached
    }

    func run(
        goal: String,
        workflow: DeviceWorkflow? = nil,
        warmUpScript: WarmUpScript? = nil,
        persona: PersonaProfile? = nil,
        onScriptProgress: @escaping (String) -> Void = { _ in },
        onScriptCheckpoint: @escaping (WarmUpScriptCheckpoint) throws -> Void = { _ in },
        onSubmissionCheckpoint: @escaping (PhoneSubmissionCheckpoint) throws -> Void = { _ in },
        onTransactionPlan: @escaping (PhoneTransactionPlan) throws -> Void = { _ in },
        onTransactionCheckpoint: @escaping (PhoneTransactionCheckpoint) throws -> Void = { _ in },
        onMetrics: @escaping (PhoneRunMetrics) -> Void = { _ in },
        onThought: (@Sendable (PhoneThoughtEntry.Kind, String) -> Void)? = nil,
        onActiveInput: (@MainActor (PhonePromptAction?) -> Void)? = nil,
        onProgress: @escaping @MainActor (String) -> Void,
        onStep: @escaping (PhoneVisionStep) -> Void
    ) async throws -> String {
        guard !isRunning else { throw PhoneVisionError.unavailable("A request is already running for this phone.") }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.count <= DevicePromptPlanner.maximumPromptLength else {
            throw PhonePromptPlanningError.needsClarification("Describe the request in at most \(DevicePromptPlanner.maximumPromptLength) characters.")
        }
        if workflow == nil, warmUpScript == nil, let interact {
            return try await runInteractive(goal: goal, persona: persona, interact: interact, onTransactionPlan: onTransactionPlan,
                onTransactionCheckpoint: onTransactionCheckpoint, onMetrics: onMetrics,
                onThought: onThought, onActiveInput: onActiveInput,
                onProgress: onProgress, onStep: onStep)
        }
        guard let compile, let classify, let inspect else { throw PhoneTransactionError.unavailable }
        if workflow == .warmUp, warmUpScript == nil {
            throw PhonePromptPlanningError.needsClarification("Choose a warm-up script before running this workflow.")
        }
        if let script = warmUpScript {
            try script.validate()
            guard workflow == .warmUp, classifyAccount != nil, classifyFailure != nil, stepBudget != nil,
                  WarmUpStateTree.expectedHandle(goal) != nil else {
                throw PhonePromptPlanningError.needsClarification("Warm-up requires a script, its contracts, and the expected account handle.")
            }
        }
        if workflow == .clearHomeScreen, prepareCleanupAction == nil { throw PhoneTransactionError.unavailable }
        let limit = workflow?.limits.maximumSteps ?? maximumSteps
        let duration = min(workflow?.limits.maximumDuration ?? maximumDuration, warmUpScript?.duration ?? .infinity)
        guard limit > 0, duration.isFinite, duration > 0 else { throw PhoneVisionError.limitReached }
        isRunning = true
        defer { isRunning = false }
        let startedAt = Date()
        var metrics = PhoneRunMetrics()
        defer {
            metrics.elapsedSeconds = Date().timeIntervalSince(startedAt)
            onMetrics(metrics)
        }
        func measured<T>(_ operation: () async throws -> T) async rethrows -> T {
            let started = Date()
            defer {
                metrics.modelSeconds += Date().timeIntervalSince(started)
                metrics.elapsedSeconds = Date().timeIntervalSince(startedAt)
                onMetrics(metrics)
            }
            return try await operation()
        }
        let captureRun = SemanticIfCaptureRecord.run(startedAt: Date(), script: warmUpScript, workflow: workflow)
        var captured = 0
        let preparationDeadline = ContinuousClock.now + .seconds(min(240, maximumDuration))
        try checkAvailability(deadline: preparationDeadline)
        onProgress("Preparing workflow…")
        let plan = try await beforeDeadline(preparationDeadline) { try await compile(goal, warmUpScript, onProgress) }
        try plan.validate(script: warmUpScript)
        // Templated watch plans and built-in watch requests read focused checkEvidence and the local playhead tracker.
        let watching = plan.watchQuery != nil || plan.phases.contains { $0.states.contains { $0.check == .playback } }
        try checkAvailability(deadline: preparationDeadline)
        let deadline = ContinuousClock.now + .seconds(duration)
        sessionDeadline = deadline
        defer { sessionDeadline = nil }
        try onTransactionPlan(plan)
        var cursor = warmUpScript.map { WarmUpScriptCursor(script: $0) }
        if let cursor { try onScriptCheckpoint(cursor.checkpoint) }
        var phaseIndex = 0
        var stateID = plan.phases[0].entry
        var visits: [String: Int] = [:]
        var phaseVisits = 0
        var phaseStarted = ContinuousClock.now
        var after = Date()
        var source: String?
        var used = Set<UUID>()
        var steps: [PhoneVisionStep] = []
        var pending: PhoneTransactionPlan.Branch?
        var pendingEvidence = ""
        var pendingIdentity = Set<String>()
        var pendingPixels: [UInt8]?
        var advanceVerified = false
        var pendingInput: String?
        var verificationAttempts = 0
        var uncertainAttempts = 0
        var recoveryAttempts: [String: Int] = [:]
        var previousInput: InputFingerprint?
        var previousPixels: [UInt8]?
        var repeatedInputs = 0
        var playback = PhonePlaybackTracker()
        var visualPlayback = PhoneVideoProgressTracker()
        visualPlayback.unscripted = warmUpScript == nil
        var dwell = PhoneWatchDwell()
        var sawReplay = false
        var submission: PhoneSubmissionCheckpoint?
        var upcoming: (phase: Int, state: String)?
        var reused: (frame: PhoneScreenFrame, observation: PhoneScreenObservation, text: PhonePlaybackTracker.Observation)?
        var rejectedCandidates: [String] = []
        var playbackSamples: [PhonePlaybackTracker.Observation] = []
        var sampledIdentity = Set<String>()
        func stateFocus(_ state: PhoneTransactionPlan.State) -> String {
            state.question ?? "Describe the visible facts relevant to these conditions:\n" + state.branches.map(\.condition).joined(separator: "\n")
        }
        func reuseTarget(after branch: PhoneTransactionPlan.Branch, from origin: Int? = nil) -> (phase: Int, state: String)? {
            let origin = origin ?? phaseIndex
            let target: (phase: Int, state: String)
            if plan.phases[origin].states.contains(where: { $0.id == branch.next }) {
                target = (origin, branch.next)
            } else if branch.next == "$done", origin + 1 < plan.phases.count {
                target = (origin + 1, plan.phases[origin + 1].entry)
            } else { return nil }
            let next = plan.phases[target.phase]
            guard !["consume", "advance"].contains(next.id),
                  let state = next.states.first(where: { $0.id == target.state }),
                  state.check == nil || state.check == .query || state.check == .popularVideo else { return nil }
            return target
        }
        func recordSubmission(_ status: PhoneSubmissionCheckpoint.State) throws {
            let checkpoint = PhoneSubmissionCheckpoint(state: status,
                activity: warmUpScript?.activity.rawValue ?? "", updatedAt: Date(),
                detail: status == .confirmed ? "Publication verified." : "Check the phone before retrying any unverified publication.")
            try onSubmissionCheckpoint(checkpoint)
            submission = checkpoint
        }
        defer { if submission?.state == .submitting { try? recordSubmission(.uncertain) } }
        func checkpoint(_ status: PhoneTransactionCheckpoint.Status, branch: String? = nil, input: String? = nil) throws {
            try onTransactionCheckpoint(.init(phase: plan.phases[phaseIndex].id, state: stateID,
                branch: branch, status: status, input: input ?? (status == .verifying ? pendingInput : nil), visits: visits))
        }
        var restarts = 0
        var resumes = 0
        var videoOnScreen = false
        var identityOnScreen = Set<String>()
        var retapped = Set<String>()
        var dismissals = 0
        var mismatch: (evidence: String, frameID: UUID)?
        var verifiedDropdownAccount: WarmUpAccountDecision?
        var searchTextRepairs = 0
        func resetPhase() {
            verifiedDropdownAccount = nil
            stateID = plan.phases[phaseIndex].entry
            pending = nil
            pendingInput = nil
            pendingEvidence = ""
            pendingIdentity = []
            pendingPixels = nil
            verificationAttempts = 0
            uncertainAttempts = 0
            visits = [:]
            recoveryAttempts = [:]
            phaseVisits = 0
            phaseStarted = ContinuousClock.now
            reused = nil
            playback.reset()
            playbackSamples.removeAll()
            sampledIdentity = []
            visualPlayback.reset()
            dwell.reset()
            sawReplay = false
            after = Date()
        }
        func restart(after error: Error, number: Int, frame: PhoneScreenFrame) async throws {
            // A partial/uncertain type is a local field problem. Do not revisit account setup and
            // replay the whole search. Reinspect once; the model chooses whether to replace text.
            if plan.phases[phaseIndex].id == "search", pending?.command?.kind == .typeText {
                guard searchTextRepairs < 1, submission == nil,
                      let field = plan.phases[phaseIndex].states.first(where: { candidate in
                          candidate.check == .query && candidate.branches.contains { $0.command?.kind == .press && $0.command?.value == "selectAll" }
                      }) else {
                    throw PhonePromptPlanningError.needsClarification("Could not verify the search field after typing. \(error.localizedDescription) Check the field before continuing.")
                }
                searchTextRepairs += 1
                onStep(.init(id: UUID(), number: number, action: "Rechecking the search field",
                    detail: "\(error.localizedDescription) Inspect the existing field before replacing any text.",
                    capturedAt: frame.capturedAt, decisionSource: "Semantic If recovery"))
                stateID = field.id
                pending = nil
                pendingInput = nil
                pendingPixels = nil
                verificationAttempts = 0
                uncertainAttempts = 0
                reused = nil
                // Preserve visits, elapsed time and input history so recovery cannot renew its budget.
                try checkpoint(.observing)
                after = Date()
                return
            }
            if plan.phases[phaseIndex].id == "search", searchTextRepairs > 0 {
                throw PhonePromptPlanningError.needsClarification("Search recovery could not verify the current screen. \(error.localizedDescription) Check the phone before continuing.")
            }
            if var active = cursor, active.step.id == .like || active.step.id == .follow {
                let skipped = active.step.title
                try active.finishStep()
                cursor = active
                try onScriptCheckpoint(active.checkpoint)
                guard !active.isComplete,
                      let next = plan.phases.firstIndex(where: { $0.id == active.step.id.rawValue }) else { throw error }
                onStep(.init(id: UUID(), number: number, action: "Skipped \(skipped.lowercased())",
                    detail: "Engagement is optional and never retapped: \(error.localizedDescription)",
                    capturedAt: frame.capturedAt, decisionSource: "Semantic If recovery"))
                phaseIndex = next
                resetPhase()
                try checkpoint(.observing)
                return
            }
            // Once the watch loop has a video playing, recovery stays in the feed and never searches again: a swipe that did not
            // move is sent again, anything else keeps watching the video on screen. Without a video on screen the run stops.
            if var active = cursor, active.script.activity == .watch, active.script.usesVideo,
               [.consume, .advance].contains(active.step.id) {
                // The item on screen is counted once: a video already watched moves on, a swipe that visibly reached a new video watches
                // it, and a swipe that did not move is sent again.
                let swiped = pending?.command?.kind == .swipe
                let lastSwipe = steps.last { if case .swipe = $0.input { true } else { false } }
                let reachedNext = swiped && lastSwipe?.screenChanged == true
                    && !(pendingIdentity.count >= 2 && identityOnScreen.count >= 2 && PhoneWatchChecks.sameItem(identityOnScreen, pendingIdentity))
                let target: WarmUpScript.StepID = active.step.id == .consume || reachedNext ? .consume : .advance
                guard videoOnScreen, resumes < Self.maximumResumes,
                      let next = plan.phases.firstIndex(where: { $0.id == target.rawValue }) else {
                    try checkpoint(.observing)
                    throw PhonePromptPlanningError.needsClarification((videoOnScreen ? "The feed did not move past the video on screen"
                        : "The feed stopped showing a video") + " after \(active.itemsCompleted) watched item(s) (\(error.localizedDescription)) Search is not repeated during a watch loop; check the phone, then run again.")
                }
                resumes += 1
                active.resume(at: target)
                let swipeMissed = target == .advance
                cursor = active
                try onScriptCheckpoint(active.checkpoint)
                onStep(.init(id: UUID(), number: number, action: !swipeMissed ? "Kept watching" : swiped ? "Swiping to the next video again" : "Moving to the next video",
                    detail: "Recovery \(resumes) of \(Self.maximumResumes) after: \(error.localizedDescription) A video is on screen, so search is not repeated.",
                    capturedAt: frame.capturedAt, decisionSource: "Semantic If recovery"))
                phaseIndex = next
                resetPhase()
                advanceVerified = false
                previousInput = nil
                previousPixels = nil
                repeatedInputs = 0
                try checkpoint(.observing)
                return
            }
            guard var active = cursor, restarts < Self.maximumRestarts, submission == nil, !active.submissionSent,
                  ![.prepareSubmission, .submit, .verifySubmission].contains(active.step.id),
                  plan.phases.first?.id == WarmUpScript.StepID.account.rawValue else { throw error }
            restarts += 1
            verifiedDropdownAccount = nil
            retapped = []
            onProgress("Rechecking the app…")
            onStep(.init(id: UUID(), number: number, action: "Rechecking the app",
                detail: "Recovery \(restarts) of \(Self.maximumRestarts) after: \(error.localizedDescription) Reinspect the current screen and verify the account again. Completed items are kept.",
                capturedAt: frame.capturedAt, decisionSource: "Semantic If recovery"))
            active.restart()
            cursor = active
            try onScriptCheckpoint(active.checkpoint)
            phaseIndex = 0
            stateID = plan.phases[0].entry
            pending = nil
            pendingInput = nil
            pendingEvidence = ""
            pendingIdentity = []
            pendingPixels = nil
            advanceVerified = false
            verificationAttempts = 0
            uncertainAttempts = 0
            visits = [:]
            recoveryAttempts = [:]
            phaseVisits = 0
            phaseStarted = ContinuousClock.now
            reused = nil
            previousInput = nil
            previousPixels = nil
            repeatedInputs = 0
            playback.reset()
            playbackSamples.removeAll()
            sampledIdentity = []
            visualPlayback.reset()
            dwell.reset()
            sawReplay = false
            try checkpoint(.observing)
            after = Date()
        }
        for number in 1...limit {
            try checkAvailability(deadline: deadline)
            let phase = plan.phases[phaseIndex]
            guard let state = phase.states.first(where: { $0.id == stateID }) else { throw PhoneTransactionError.invalidPlan }
            phaseVisits += 1
            var operationDeadline = deadline
            if let cursor {
                // The executing phase owns the budget: a consume duration skip moves the cursor to advance before its swipe is verified.
                let step = WarmUpScript.StepID(rawValue: phase.id) ?? cursor.step.id
                guard let budget = stepBudget?(cursor.script, step) else { throw PhoneTransactionError.unavailable }
                operationDeadline = min(deadline, phaseStarted + .seconds(budget.maxSeconds))
                guard phaseVisits <= budget.maxPlannerDecisions else {
                    guard step == .open else { throw PhoneVisionError.limitReached }
                    throw PhonePromptPlanningError.needsClarification("No qualifying result was found within this step's \(budget.maxPlannerDecisions) checks. The query and threshold were not changed; check the phone before continuing.")
                }
                onScriptProgress(cursor.progress)
            }
            try checkAvailability(deadline: operationDeadline)
            try checkpoint(pending == nil ? .observing : .verifying, branch: pending?.id)
            upcoming = pending.flatMap { reuseTarget(after: $0) }
            // Prepare a bounded chain of observation-only transitions. Inputs always end the chain.
            var preparedTargets: [(phase: Int, state: String)] = [upcoming ?? (phaseIndex, stateID)]
            var targetIndex = 0
            while targetIndex < preparedTargets.count, preparedTargets.count < 4 {
                let target = preparedTargets[targetIndex]
                if let candidate = plan.phases[target.phase].states.first(where: { $0.id == target.state }) {
                    for branch in candidate.branches where branch.command == nil {
                        if let next = reuseTarget(after: branch, from: target.phase),
                           !preparedTargets.contains(where: { $0 == next }), preparedTargets.count < 4 {
                            preparedTargets.append(next)
                        }
                    }
                }
                targetIndex += 1
            }
            var focus = pending.map { "Describe the current evidence for this expected result: \($0.expected)" } ?? stateFocus(state)
            if let upcoming, let next = plan.phases[upcoming.phase].states.first(where: { $0.id == upcoming.state }) {
                focus += "\nAlso answer the next check on this same screen, in evidence and checkEvidence: " + stateFocus(next)
            }
            let frame: PhoneScreenFrame
            let observation: PhoneScreenObservation
            let text: PhonePlaybackTracker.Observation
            if let reuse = reused {
                reused = nil
                metrics.reusedObservations += 1
                (frame, observation, text) = reuse
            } else {
                // Inspect and decide together. The optional next-state answer can be reused only on this frame,
                // after the pending action has passed all postconditions and no intervening input was sent.
                let candidateContext = rejectedCandidates.isEmpty ? "" : "\nRejected candidates in this search (do not reopen):\n" + rejectedCandidates.joined(separator: "\n")
                let prior = (pending.map { "Expected result: \($0.expected)\nBefore input:\n\(pendingEvidence)" } ?? "") + candidateContext
                var questions = [pending.map {
                    PhoneTransactionQuestion.verification(phase: phase.id, state: state, branch: $0, evidence: prior,
                        watching: watching && (warmUpScript?.usesVideo ?? true))
                } ?? PhoneTransactionQuestion.branch(phase: phase.id, state: state, evidence: "Current workflow phase: \(phase.id)." + candidateContext)]
                for target in preparedTargets {
                    let nextPhase = plan.phases[target.phase]
                    if let next = nextPhase.states.first(where: { $0.id == target.state }),
                       !questions.contains(where: { $0.id == "\(nextPhase.id).\(next.id)" }),
                       pending == nil || upcoming != nil {
                        questions.append(.branch(phase: nextPhase.id, state: next, evidence: "Following state; execute only after preceding conditions are verified." + candidateContext))
                    }
                }
                if let cursor,
                   cursor.step.id == .account
                    ? (preparedTargets.contains { target in plan.phases[target.phase].states.contains { $0.id == target.state && $0.accountGate == true } }
                       || !phase.states.contains(where: { $0.accountGate == true }))
                    : plan.watchQuery == nil {
                    questions += semanticQuestions?(cursor.script, cursor.step.id) ?? []
                }
                let requestedQuestions = questions
                let requestedAfter = after
                frame = try await beforeDeadline(operationDeadline) { [self] in try await capture(requestedAfter) }
                try validate(frame: frame, after: after, sourceID: source, usedIDs: used)
                source = frame.sourceID
                used.insert(frame.id)
                onProgress(pending == nil ? "Reading the iPhone screen…" : "Checking the result on the iPhone…")
                let request = focus
                let platform = warmUpScript?.network.rawValue ?? ""
                let observationDeadline = operationDeadline
                async let recognizedText = beforeDeadline(observationDeadline) { [self] in await readText(frame, platform) }
                metrics.inspectionCalls += 1
                observation = try await measured {
                    try await beforeDeadline(observationDeadline) { [self] in
                        if let observe { return try await observe(frame, request, requestedQuestions) }
                        return try await inspect(frame)
                    }
                }
                text = try await recognizedText
            }
            try checkAvailability(deadline: operationDeadline)
            try checkFrameAge(frame)
            videoOnScreen = observation.video != nil
            identityOnScreen = PhoneWatchChecks.identity(of: observation, text: text, network: warmUpScript?.network)
            if let last = steps.indices.last, steps[last].input != nil, steps[last].screenChanged == nil {
                if let before = steps[last].beforeFrame {
                    steps[last].screenChanged = !PhoneScreenComparison.sameScreen(before.cgImage, frame.cgImage)
                    steps[last].beforeFrame = nil
                }
            }
            let screenText = text.regions.map(\.text).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            let evidence = watching
                ? (observation.checkEvidence ?? observation.evidence)
                : observation.evidence + (screenText.isEmpty ? "" : "\nOCR:\n" + screenText)
            let signals = PhoneScreenSignal.matching(text.regions, network: warmUpScript?.network)
            let keyboard = observation.keyboardVisible ?? (PhoneWatchChecks.keyboardVisible(in: text) ? true : nil)
            func record(_ question: PhoneTransactionQuestion?, _ source: SemanticIfCaptureRecord.Source,
                        _ selected: String?, _ scores: PhoneTransactionAnswer? = nil, rejection: String? = nil) {
                guard let recordDecision else { return }
                captured += 1
                recordDecision(.init(run: captureRun, sequence: captured, capturedAt: frame.capturedAt, phase: phase.id,
                    state: state.id, pending: pending?.id, question: question, source: source, selected: selected,
                    probabilities: scores?.probabilities, margin: scores?.margin, observation: observation,
                    regions: text.regions.map(SemanticIfCaptureRecord.Region.init),
                    signals: PhoneScreenSignal.allCases.filter { signals.contains($0) },
                    decisionEvidence: scores?.evidence, verificationFailure: rejection, textReadback: scores?.textReadback), frame.jpegData)
            }
            // An in-app sheet or alert that no branch here handles is closed the way a person would: one safe dismiss tap, then observe again.
            let handlesDialog = state.branches.contains { branch in
                branch.command != nil && branch.requiredScreens?.contains(.dialog) == true && (branch.signal.map { signals.contains($0) } ?? true)
            }
            let readingAccountPicker = state.accountPicker == true
                || pending.map { awaiting in phase.states.contains { $0.id == awaiting.next && $0.accountPicker == true } } == true
            if observation.state == .dialog, !readingAccountPicker, dismissals < Self.maximumDismissals, submission == nil,
               cursor.map({ ![.prepareSubmission, .submit, .verifySubmission].contains($0.step.id) }) ?? watching, !signals.contains(.passcode),
               pending?.signal != .dismissControl, pending?.expectedScreen != .dialog,
               pending?.expectedSignal.map({ signals.contains($0) }) != true,
               !handlesDialog || (pending != nil && pending?.command?.kind != .wait) {
                let command = PhoneTransactionPlan.Command(kind: .tap, value: PhoneTransactionCompiler.interruptTarget, destination: "", seconds: 0)
                metrics.locationCalls += 1
                let decision = try await measured {
                    try await beforeDeadline(operationDeadline) { [self] in try await decide(command.locatorRequest, frame, []) }
                }
                if let action = try? command.resolved(using: decision), case .tap(let x, let y) = action,
                   PhoneWatchChecks.safeDismissTap(x: x, y: y, regions: text.regions) {
                    // Only a sheet that has settled is dismissed; one still animating is observed again.
                    try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                    let settled = try await beforeDeadline(operationDeadline) { [self] in try await capture(Date()) }
                    guard PhoneScreenComparison.sameScreen(frame.cgImage, settled.cgImage) else {
                        after = Date()
                        continue
                    }
                    try DevicePromptPlanner.validate(.init(actions: [action]))
                    try checkRepeatedInput(.action(action), pixels: PhoneScreenComparison.screenFingerprint(frame.cgImage),
                        previousInput: &previousInput, previousPixels: &previousPixels, repeatedInputs: &repeatedInputs)
                    dismissals += 1
                    record(nil, .deterministic, "dismiss")
                    try checkpoint(.dispatching, branch: "dismiss", input: action.modelInputDescription)
                    onStep(.init(id: UUID(), number: number, action: "Closed a popup",
                        detail: "Observed: \(observation.evidence)", capturedAt: frame.capturedAt, input: action,
                        decisionSource: "Semantic If interrupt"))
                    try checkAvailability(deadline: operationDeadline)
                    try checkFrameAge(frame)
                    try await beforeDeadline(operationDeadline) { [self] in try await perform(action) }
                    try checkpoint(.verifying, branch: "dismiss", input: action.modelInputDescription)
                    try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                    after = Date()
                    continue
                }
            }
            if pending == nil, let screens = state.requiredScreens, !screens.contains(observation.state) {
                record(nil, .deterministic, nil)
                onStep(.init(id: UUID(), number: number, action: "Unexpected screen",
                    detail: "Observed: \(observation.evidence)", capturedAt: frame.capturedAt))
                try await restart(after: PhonePromptPlanningError.needsClarification(
                    "The screen changed before this workflow step. No input was sent. " + observation.evidence), number: number, frame: frame)
                continue
            }
            // A wait sent no input, so a dialog that interrupts it is handled by observing the same state again.
            if pending?.command?.kind == .wait, observation.state == .dialog, state.requiredScreens?.contains(.dialog) == true {
                record(nil, .deterministic, nil)
                pending = nil
                verificationAttempts = 0
                reused = (frame, observation, text)
                continue
            }
            var context = evidence
            var playbackEvidence: PhonePlaybackEvidence?
            if cursor.map({ $0.step.id == .consume && $0.script.usesVideo }) ?? (watching && phase.id == "consume") {
                let identity = PhoneWatchChecks.identity(of: observation, text: text, network: warmUpScript?.network)
                var sampledReplay = false
                if identity.count >= 2, PhoneWatchChecks.sameItem(identity, sampledIdentity) {
                    for sample in playbackSamples { sampledReplay = playback.observe(sample).replayCandidate || sampledReplay }
                }
                playbackSamples.removeAll()
                let measured = playback.observe(text)
                let visual = visualPlayback.observe(observation.video, identity: identity, at: frame.capturedAt)
                let result = watching
                    ? PhonePlaybackEvidence(summary: measured.summary + "\n" + visual.summary,
                        replayCandidate: sampledReplay || measured.replayCandidate || visual.replayCandidate,
                        durationSeconds: measured.durationSeconds ?? visual.durationSeconds,
                        isAdvancing: measured.isAdvancing || visual.isAdvancing)
                    : measured
                playbackEvidence = result
                sawReplay = sawReplay || result.replayCandidate
                if cursor == nil, let duration = result.durationSeconds, duration > 240 {
                    throw PhonePromptPlanningError.needsClarification("This video is about \(Int((Double(duration) / 60).rounded())) minutes long, longer than one request can watch. Swipe on the phone, or ask again on a shorter video.")
                }
                // Without a script, only a video whose playhead is unreadable completes by playing through its length.
                if cursor == nil, observation.video?.progress != nil { dwell.reset() }
                if let limit = cursor.map({ $0.script.maximumVideoDurationSeconds }) ?? 240,
                   dwell.observe(identity: identity, playing: observation.video?.playing, at: frame.capturedAt,
                       duration: result.durationSeconds, limit: limit) {
                    sawReplay = true
                    context += "\nPlayback: the same video played continuously past its full length."
                }
                context += "\nPlayback: \(result.summary)\nMeasured replay in this step: \(sawReplay)."
            }
            var account: WarmUpAccountDecision?
            var failure: WarmUpFailureDecision?
            var owned: String?
            if let cursor {
                if cursor.step.id != .account, plan.watchQuery == nil {
                    context += "\nPhase: \(cursor.step.id.rawValue). Advance already sent: \(cursor.advanceSent). Submission already sent: \(cursor.submissionSent)."
                }
                if cursor.step.id == .account {
                    if state.accountGate == true || !phase.states.contains(where: { $0.accountGate == true }) {
                        guard let classifyAccount else { throw PhoneTransactionError.unavailable }
                        // Reusing a screenshot is not independent confirmation of an account mismatch.
                        if mismatch?.frameID == frame.id { after = Date(); continue }
                        account = try await beforeDeadline(operationDeadline) { try await classifyAccount(frame, observation, cursor.script, goal, state.accountGate == true && state.accountPicker == true) }
                        guard let account else { throw PhoneTransactionError.unavailable }
                        if state.accountPicker == true { verifiedDropdownAccount = account.outcome == .matches ? account : nil }
                        // A handle mismatch stops only when a second frame reads the same wrong handle.
                        if account.outcome == .signedOut || (account.outcome == .mismatch && mismatch?.evidence == account.evidence) {
                            throw PhonePromptPlanningError.needsClarification(account.evidence)
                        }
                        mismatch = account.outcome == .mismatch ? (account.evidence, frame.id) : nil
                        if state.accountGate == true || state.branches.contains(where: { $0.next == "$done" }) {
                            context += "\nAccount: \(account.outcome.rawValue)."
                        }
                    }
                } else if plan.watchQuery == nil, let classifyFailure {
                    owned = Self.runnerFailure(step: cursor.step.id, observation: observation,
                        duration: playbackEvidence?.durationSeconds, limit: cursor.script.maximumVideoDurationSeconds)
                    if owned == nil {
                        let summary = playbackEvidence?.summary
                        failure = try await beforeDeadline(operationDeadline) { try await classifyFailure(frame, observation, cursor.script, cursor.step.id, summary) }
                        guard let failure else { throw PhoneTransactionError.unavailable }
                        if failure.terminal, failure.failureModeID != nil {
                            throw PhonePromptPlanningError.needsClarification(failure.evidence)
                        }
                    }
                    context += "\nFailure: \(owned ?? failure?.failureModeID ?? "none")."
                }
            }
            var question: PhoneTransactionQuestion
            var shortCircuit: String?
            var unoffered = false
            let comparesItem = pending?.command?.kind == .swipe && (phase.id == "consume" || phase.id == "advance")
            if let pending {
                let verificationEvidence = watching && !comparesItem ? evidence : context + "\nBefore input:\n" + pendingEvidence
                question = .verification(phase: phase.id, state: state, branch: pending, evidence: verificationEvidence,
                    watching: watching && (warmUpScript?.usesVideo ?? true))
            } else {
                let key = "\(phase.id).\(state.id)"
                visits[key, default: 0] += 1
                guard visits[key, default: 0] <= state.maximumVisits else {
                    try await restart(after: PhoneVisionError.limitReached, number: number, frame: frame)
                    continue
                }
                // Enforce declared screen and input constraints on the LLM selection before any action.
                let signInVisible = AccountScreenPrompt.hasSignInControls(text.regions.filter { $0.confidence >= 0.6 }.map(\.text))
                let engagementState = Self.engagementBranch(check: state.check, video: observation.video)
                // A frame without any readable text (a logo splash, a failed OCR pass) cannot gate: the LLM decides, but never toward a signal-gated stop.
                let readable = text.regions.contains { $0.confidence >= 0.6 }
                let named = state.app.map { app in
                    state.id == "start" ? (observation.state == .foregroundApp && PhoneScreenSignal.foregroundApp(app, evidence: observation.checkEvidence ?? observation.evidence))
                        : PhoneScreenSignal.names(app, evidence: observation.checkEvidence ?? observation.evidence, regions: text.regions)
                }
                let branchQuestion = PhoneTransactionQuestion.branch(phase: phase.id, state: state, evidence: context)
                let visualSelection = observation.semanticDecisions?.compactMap { $0.answer(for: branchQuestion, frameID: frame.id) }.first?.selected
                let branches = state.branches.filter { branch in
                    // A same-frame visual choice can recognize controls whose labels OCR missed.
                    // Terminal conditions and measured engagement restrictions keep their guards.
                    let visuallySupported = branch.next != "$stop" && visualSelection == branch.id
                    return (branch.requiredScreens?.contains(observation.state) ?? true)
                        && (branch.keyboard == nil || keyboard == nil || branch.keyboard == keyboard)
                        && (branch.id != "login" || signInVisible || (plan.watchQuery == nil && cursor?.step.id != .account))
                        && (visuallySupported || (branch.signal.map { readable ? signals.contains($0) : branch.next != "$stop" } ?? true))
                        && (!readable || branch.absentSignal.map { !signals.contains($0) || (visuallySupported && ![.adLabel, .passcode].contains($0)) } ?? true)
                        && (branch.video.map { $0 == (observation.video != nil) } ?? true)
                        && (branch.named.map { $0 == named } ?? true)
                        && (engagementState.map { $0 == branch.id } ?? true)
                }
                // Taps toggle likes and follows, so engage only on Codex's explicit structured reading.
                guard !branches.isEmpty || state.check == nil, engagementState != nil || (state.check != .like && state.check != .follow) else {
                    record(nil, .deterministic, nil)
                    try await restart(after: PhoneTransactionError.uncertain, number: number, frame: frame)
                    continue
                }
                unoffered = branches.isEmpty
                // The only survivor whose positive signal matched (a visible dismiss control wins over the screen it covers),
                // or a lone survivor of the state's screen partition, skips the LLM; never stop without a signal.
                let signaled = readable ? branches.filter { $0.signal != nil } : []
                let dismiss = signaled.filter { $0.signal == .dismissControl }
                let positive = signaled.count == 1 ? signaled.first : dismiss.count == 1 ? dismiss.first : nil
                if state.check == nil || state.check == .query || positive != nil,
                   let only = positive ?? (branches.count == 1 ? branches.first : nil),
                   positive != nil || (only.next != "$stop" && state.branches.allSatisfy { $0.requiredScreens != nil }) {
                    shortCircuit = only.id
                }
                if let engagementState { shortCircuit = engagementState }
                if let owned, let recovery = branches.first(where: { $0.id == owned }), recovery.next != "$stop" {
                    shortCircuit = recovery.id
                }
                question = .init(id: key, evidence: context,
                    options: branches.map { .init(id: $0.id, description: $0.condition) }
                        + [.init(id: "unknown", description: "None of the listed conditions is clearly supported by the current evidence.")],
                    question: state.question ?? "Which condition is clearly supported by the current screen evidence?")
            }
            if pending == nil, let check = state.check,
               let visualQuestion = PhoneWatchChecks.question(id: question.id, check: check, evidence: evidence, video: observation.video) {
                question = visualQuestion
            }
            let verifyingWatchSwipe = watching && (warmUpScript?.usesVideo ?? true) && comparesItem
            if verifyingWatchSwipe,
               let visualQuestion = PhoneWatchChecks.question(id: question.id, check: .advance, evidence: evidence, video: observation.video) {
                question = visualQuestion
            }
            let declared = pending.map { $0.expectedVideo != nil || $0.expectedKeyboard != nil || $0.expectedSignal != nil || $0.expectedTab != nil } ?? false
            let verifyingWatchPlayback = watching && pending != nil && state.check == .playback && !verifyingWatchSwipe && !declared
            if verifyingWatchPlayback,
               let visualQuestion = PhoneWatchChecks.question(id: question.id, check: .playback, evidence: evidence, video: observation.video) {
                question = visualQuestion
            }
            if watching, observation.video != nil, question.options.contains(where: { $0.id == "player" }) {
                question = .init(id: question.id, evidence: question.evidence,
                    options: question.options.filter { !["results", "profile"].contains($0.id) }, question: question.question)
            }
            var unmetReasons: [String] = []
            if let awaiting = pending {
                if let expected = awaiting.expectedScreen, expected != observation.state { unmetReasons.append("Expected \(expected.rawValue), observed \(observation.state.rawValue).") }
                if let expected = awaiting.expectedVideo, expected != (observation.video != nil) { unmetReasons.append("The required player state is not visible.") }
                if let expected = awaiting.expectedKeyboard, let keyboard, expected != keyboard { unmetReasons.append("The keyboard state contradicts the expected result.") }
                if awaiting.named == true, observation.state == .foregroundApp, let app = state.app,
                   ![observation.checkEvidence, observation.evidence].compactMap({ $0 }).contains(where: { PhoneScreenSignal.names(app, evidence: $0, regions: text.regions) }) {
                    unmetReasons.append("The foreground app could not be verified as \(app).")
                }
            }
            let unmet = !unmetReasons.isEmpty
            // OCR and prose patterns can corroborate a result, but missing matches cannot disprove
            // a screenshot-grounded decision. Small UI changes also evade whole-screen fingerprints.
            let declaredConfirmed = declared && pending.map { awaiting in
                (awaiting.expectedVideo.map { $0 == (observation.video != nil) } ?? true)
                    && (awaiting.expectedKeyboard.map { $0 == keyboard } ?? true)
                    && (awaiting.expectedSignal.map { signals.contains($0) } ?? true)
                    && (awaiting.expectedTab.map { PhoneWatchChecks.selectsTab($0, in: [observation.checkEvidence, observation.evidence].compactMap { $0 }) } ?? true)
            } == true
            let decidedCheck: PhoneTransactionPlan.State.Check? = verifyingWatchPlayback ? .playback : pending == nil ? state.check : nil
            let currentIdentity = PhoneWatchChecks.identity(of: observation, text: text, network: warmUpScript?.network)
            let nextPost = comparesItem && watching && (warmUpScript?.usesVideo == false || observation.video != nil)
                && pendingIdentity.count >= 2 && currentIdentity.count >= 2 && !PhoneWatchChecks.sameItem(currentIdentity, pendingIdentity)
            let typedVisible = question.expectedText.map { PhoneWatchChecks.queryVisible($0, in: text) }
            onProgress("Checking the current screen…")
            var selected: String?
            var source = SemanticIfCaptureRecord.Source.llm
            var scores: PhoneTransactionAnswer?
            if pending == nil, state.accountGate == true {
                guard let account else { throw PhoneTransactionError.unavailable }
                selected = account.outcome == .matches ? "matches" : "unreadable"
                source = .account
                scores = .init(selected: selected, probabilities: account.probabilities, margin: account.margin)
            } else if let failure, failure.uncertain || (pending == nil && failure.failureModeID != nil) {
                selected = failure.uncertain ? nil : failure.failureModeID
                source = .failure
                scores = .init(selected: selected, probabilities: failure.probabilities, margin: failure.margin)
            } else if unmet || unoffered {
                source = .deterministic
            } else if let answer = observation.semanticDecisions?.compactMap({ $0.answer(for: question, frameID: frame.id) }).first {
                // The LLM's answer, including abstention, takes precedence over local routing shortcuts.
                // Declared constraints above and measured postconditions below can still veto execution.
                selected = answer.selected
                scores = answer
            } else if let shortCircuit {
                selected = shortCircuit
                source = .shortCircuit
            } else if pending != nil, state.check == .like || state.check == .follow {
                selected = Self.engagementBranch(check: state.check, video: observation.video).flatMap { $0 == pending?.id ? nil : "confirmed" }
                source = .deterministic
            } else if declaredConfirmed || typedVisible == true || nextPost {
                selected = "confirmed"
                source = .deterministic
            } else if let check = decidedCheck,
                      let answer = PhoneWatchChecks.answer(check: check, video: observation.video, signals: signals,
                          advancing: playbackEvidence?.isAdvancing == true) {
                selected = answer
                source = .deterministic
            } else {
                let currentQuestion = question
                metrics.classificationCalls += 1
                let answer = try await measured { try await beforeDeadline(operationDeadline) { try await classify(currentQuestion, frame) } }
                scores = answer
                selected = answer.selected
                if let answer = selected, !currentQuestion.options.contains(where: { $0.id == answer }) { selected = nil }
            }
            if pending == nil { record(question, source, selected, scores) }
            if pending == nil, source == .failure || selected == owned, let mode = selected {
                if state.branches.contains(where: { $0.id == mode }) {
                    recoveryAttempts[mode, default: 0] += 1
                    guard recoveryAttempts[mode, default: 0] <= WarmUpFailureClassifier.attemptLimit(for: mode) else {
                        throw PhoneTransactionError.uncertain
                    }
                } else { selected = nil }
            }
            if pending == nil, source != .shortCircuit, let check = state.check {
                selected = PhoneWatchChecks.branch(for: selected, check: check, evidence: observation.evidence,
                    duration: playbackEvidence?.durationSeconds, limit: cursor?.script.maximumVideoDurationSeconds,
                    replay: sawReplay, advanceSent: cursor?.advanceSent == true)
                if check == .advance, selected == "alreadySent", !advanceVerified { selected = nil }
            }
            if verifyingWatchSwipe { selected = selected == "player" || selected == "confirmed" ? "confirmed" : nil }
            if verifyingWatchPlayback {
                selected = selected == "playing" || (pending?.command?.kind == .wait && selected == "paused") ? "confirmed" : nil
            }
            try checkAvailability(deadline: operationDeadline)
            try checkFrameAge(frame)
            var verificationFailure: String?
            func recordUnverifiedObservation() {
                let step = PhoneVisionStep(id: UUID(), number: number, action: "Screen condition not verified",
                    detail: "Observed: \(observation.evidence)\nChecking: \(pending?.expected ?? focus)"
                        + (verificationFailure.map { "\nNot verified: " + $0 } ?? ""), capturedAt: frame.capturedAt)
                steps.append(step)
                onStep(step)
            }
            let branch: PhoneTransactionPlan.Branch
            var verified = false
            if let awaiting = pending {
                var reasons = unmetReasons
                if let expected = question.expectedText {
                    if let readback = scores?.textReadback {
                        if readback.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != expected.lowercased() {
                            reasons.append("The field reads \(String(reflecting: readback)); expected \(String(reflecting: expected)).")
                        }
                    } else if typedVisible != true {
                        reasons.append("The field text was not readable; the requested text has not been confirmed.")
                    }
                }
                if comparesItem {
                    let sameItem = pendingIdentity.count >= 2 && PhoneWatchChecks.sameItem(currentIdentity, pendingIdentity)
                    if sameItem || (watching && (pendingIdentity.count < 2 || currentIdentity.count < 2)) {
                        reasons.append("A different item has not been verified.")
                    } else if plan.watchQuery != nil, selected == "confirmed" { advanceVerified = true }
                }
                if Self.engagementBranch(check: state.check, video: observation.video) == awaiting.id { reasons.append("The engagement control has not changed state.") }
                if !reasons.isEmpty { selected = nil }
                if selected != "confirmed", reasons.isEmpty { reasons.append(scores?.evidence.isEmpty == false ? scores!.evidence : "The model did not confirm the expected result.") }
                verificationFailure = reasons.isEmpty ? nil : reasons.joined(separator: " ")
                record(question, source, selected, scores, rejection: verificationFailure)
                guard selected == "confirmed", !unmet,
                      awaiting.expectedScreen == nil || awaiting.expectedScreen == observation.state else {
                    recordUnverifiedObservation()
                    verificationAttempts += 1
                    // A tap meant to open a video that left the same page on screen is tapped again from its state, as a person
                    // would, within the state's visits; taps that toggle or publish (like, follow, submit) are never repeated.
                    // Only once per state, and only while the same page is provably still there (unchanged or showing its result tabs).
                    if verificationAttempts >= 2, awaiting.command?.kind == .tap, awaiting.expectedVideo == true, observation.video == nil,
                       !retapped.contains("\(phase.id).\(state.id)"),
                       pendingPixels.map({ PhoneScreenComparison.sameScreen($0, PhoneScreenComparison.screenFingerprint(frame.cgImage)) }) == true || signals.contains(.resultsTabs),
                       state.requiredScreens?.contains(observation.state) ?? true, state.check != .like, state.check != .follow,
                       cursor.map({ ![.prepareSubmission, .submit, .verifySubmission].contains($0.step.id) }) ?? true {
                        retapped.insert("\(phase.id).\(state.id)")
                        pending = nil
                        pendingInput = nil
                        pendingPixels = nil
                        verificationAttempts = 0
                        try checkpoint(.observing)
                        after = Date()
                        continue
                    }
                    guard selected != "failed", verificationAttempts < 3 else {
                        let error = PhonePromptPlanningError.needsClarification(verificationFailure ?? PhoneTransactionError.uncertain.localizedDescription)
                        try await restart(after: error, number: number, frame: frame)
                        continue
                    }
                    let delay = Self.observationDelay(observation, capturedAt: frame.capturedAt, fallback: 1)
                    if delay > 0 { try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(delay)) } }
                    after = Date()
                    continue
                }
                branch = awaiting
                verified = true
                pending = nil
                pendingInput = nil
                pendingPixels = nil
                verificationAttempts = 0
            } else {
                guard let selected, selected != "unknown" else {
                    recordUnverifiedObservation()
                    uncertainAttempts += 1
                    if uncertainAttempts >= 3, cursor == nil, state.check == .playback, observation.video == nil {
                        throw PhonePromptPlanningError.needsClarification("The phone isn't showing a playing video to watch to the end.")
                    }
                    guard uncertainAttempts < 3 else {
                        try await restart(after: PhoneTransactionError.uncertain, number: number, frame: frame)
                        continue
                    }
                    try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                    after = Date()
                    continue
                }
                guard let chosen = state.branches.first(where: { $0.id == selected }) else { throw PhoneTransactionError.invalidPlan }
                guard chosen.requiredScreens?.contains(observation.state) ?? true else {
                    recordUnverifiedObservation()
                    try await restart(after: PhoneTransactionError.uncertain, number: number, frame: frame)
                    continue
                }
                branch = chosen
                uncertainAttempts = 0
                if let command = branch.command {
                    // A page still loading reflows its controls under a tap (TikTok's results tabs); wait for it like a person would.
                    if command.kind == .tap, uncertainAttempts < 2,
                       PhoneWatchChecks.loading([observation.checkEvidence, observation.evidence].compactMap { $0 }) {
                        recordUnverifiedObservation()
                        uncertainAttempts += 1
                        try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                        after = Date()
                        continue
                    }
                    var decision: PhoneVisionDecision?
                    if command.needsLocation {
                        if let semantic = observation.semanticDecisions?.first(where: {
                            $0.frameID == frame.id && $0.question.id == "\(phase.id).\(state.id)"
                                && $0.question.inputs?[branch.id] == command
                        }) {
                            // Null or a different branch is not permission to issue another input.
                            if semantic.answer.selected != nil, let input = semantic.answer.input, input.branch == branch.id {
                                decision = try input.decision(for: command)
                            }
                        } else {
                            metrics.locationCalls += 1
                            decision = try await measured {
                                try await beforeDeadline(operationDeadline) { [self] in
                                    try await decide(command.locatorRequest, frame, [])
                                }
                            }
                        }
                    }
                    let action: PhonePromptAction?
                    do {
                        action = try command.resolved(using: decision)
                        if case .tap(let x, let y) = action, branch.signal == .dismissControl,
                           !PhoneWatchChecks.safeDismissTap(x: x, y: y, regions: text.regions) { throw PhoneTransactionError.invalidLocation }
                        // Taps toggle Follow and Subscribe; only the engagement steps may touch them.
                        if case .tap(let x, let y) = action, state.check != .like, state.check != .follow,
                           PhoneWatchChecks.nearFollow(x: x, y: y, regions: text.regions) { throw PhoneTransactionError.invalidLocation }
                    }
                    catch {
                        if state.check == .like || state.check == .follow {
                            try await restart(after: error, number: number, frame: frame)
                            continue
                        }
                        // The target may not be on screen yet (a splash or loading frame): retry on a fresh frame.
                        guard error is PhonePromptPlanningError || (error as? PhoneTransactionError) == .invalidLocation else { throw error }
                        recordUnverifiedObservation()
                        uncertainAttempts += 1
                        guard uncertainAttempts < 3 else {
                            try await restart(after: error, number: number, frame: frame)
                            continue
                        }
                        try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                        after = Date()
                        continue
                    }
                    try checkAvailability(deadline: operationDeadline)
                    try checkFrameAge(frame)
                    if var action {
                        try DevicePromptPlanner.validate(.init(actions: [action]))
                        try cursor?.validate(action, observedVideoDuration: playbackEvidence?.durationSeconds)
                        if cursor?.step.id == .consume, action == .swipe(.up) {
                            guard let limit = cursor?.script.maximumVideoDurationSeconds,
                                  let duration = playbackEvidence?.durationSeconds, duration > limit else {
                                throw PhoneTransactionError.uncertain
                            }
                        }
                        if workflow == .clearHomeScreen, let prepareCleanupAction {
                            let proposed = action
                            let checked = try await beforeDeadline(operationDeadline) { try await prepareCleanupAction(proposed, frame) }
                            if case .tap = checked, case .tap = action { action = checked }
                            else if checked != action { throw PhoneTransactionError.invalidLocation }
                        }
                        if cursor?.step.id == .prepareSubmission || cursor?.step.id == .submit || workflow == .createContent {
                            let final = cursor?.step.id == .submit
                            let proposed = action
                            try await beforeDeadline(operationDeadline) { [self] in try await validateSubmissionAction(proposed, frame, final) }
                        }
                        if case .swipe = action, phase.id == "consume" || phase.id == "advance" {
                            let identity = PhoneWatchChecks.identity(of: observation, text: text, network: warmUpScript?.network)
                            if watching {
                                guard identity.count >= 2 else {
                                    // Without the current item's identity the next one cannot be verified; look again before swiping.
                                    if cursor == nil, uncertainAttempts < 2 {
                                        recordUnverifiedObservation()
                                        uncertainAttempts += 1
                                        try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(1)) }
                                        after = Date()
                                        continue
                                    }
                                    try await restart(after: PhoneTransactionError.uncertain, number: number, frame: frame)
                                    continue
                                }
                                advanceVerified = false
                            }
                            pendingIdentity = identity
                        }
                        let pixels = PhoneScreenComparison.screenFingerprint(frame.cgImage)
                        try checkRepeatedInput(.action(action), pixels: pixels,
                            previousInput: &previousInput, previousPixels: &previousPixels, repeatedInputs: &repeatedInputs)
                        if cursor?.step.id == .submit {
                            guard submission?.state == .preparing else { throw PhoneTransactionError.uncertain }
                            try recordSubmission(.submitting)
                        }
                        pendingInput = action.modelInputDescription
                        try checkpoint(.dispatching, branch: branch.id, input: pendingInput)
                        let step = PhoneVisionStep(id: UUID(), number: number, action: description(of: action),
                            detail: "Observed: \(observation.evidence)\nExpected after input: \(branch.expected)", capturedAt: frame.capturedAt,
                            input: action, decisionSource: "Semantic If transaction", accountCheck: account, failureCheck: failure)
                        onStep(step)
                        try checkAvailability(deadline: operationDeadline)
                        try checkFrameAge(frame)
                        let dispatchedAction = action
                        try await beforeDeadline(operationDeadline) { [self] in try await perform(dispatchedAction) }
                        if phase.id == "open", state.check == .popularVideo,
                           ["below", "threshold-unreadable", "opened-account-or-ad"].contains(branch.id), let video = observation.video {
                            let rejected = "\(video.creator) | \(video.caption) | \(branch.id)"
                            if !rejectedCandidates.contains(rejected) { rejectedCandidates.append(rejected) }
                            rejectedCandidates = Array(rejectedCandidates.suffix(40))
                        }
                        pendingPixels = Self.changesScreen(command, check: state.check) ? pixels : nil
                        cursor?.didPerform(action)
                        if let cursor { try onScriptCheckpoint(cursor.checkpoint) }
                        var capturedStep = step
                        capturedStep.beforeFrame = frame
                        steps.append(capturedStep)
                        playback.reset()
                        playbackSamples.removeAll()
                        sampledIdentity = []
                        visualPlayback.reset()
                        dwell.reset()
                        sawReplay = false
                    } else {
                        pendingPixels = nil
                        let delay = Self.observationDelay(observation, capturedAt: frame.capturedAt, fallback: command.seconds)
                        if delay > 0 {
                            // Read timer measurements locally between LLM decisions. These samples never send inputs
                            // or complete a watch; the next model observation must still show the same video.
                            let canSample = phase.id == "consume" && observation.nextObservationSeconds != nil
                                && observation.video?.playing == true && identityOnScreen.count >= 2
                                && PhonePlaybackTracker.hasReadableTimer(text)
                            if canSample {
                                sampledIdentity = identityOnScreen
                                let sampleDeadline = ContinuousClock.now + .seconds(delay)
                                var sampleAfter = frame.capturedAt
                                while ContinuousClock.now < sampleDeadline {
                                    let remaining = Date().timeIntervalSince(frame.capturedAt)
                                    let interval = min(1.0, max(0, min(observation.nextObservationSeconds ?? delay, 10) - remaining))
                                    if interval <= 0 { break }
                                    try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(interval)) }
                                    let requestedAfter = sampleAfter
                                    let sample = try await beforeDeadline(operationDeadline) { [self] in try await capture(requestedAfter) }
                                    try validate(frame: sample, after: sampleAfter, sourceID: frame.sourceID, usedIDs: used)
                                    used.insert(sample.id)
                                    sampleAfter = sample.capturedAt
                                    let platform = warmUpScript?.network.rawValue ?? ""
                                    let sampleLimit = operationDeadline
                                    let reading = try await beforeDeadline(sampleLimit) { [self] in await readText(sample, platform) }
                                    playbackSamples.append(reading)
                                    metrics.localPlaybackSamples += 1
                                }
                            } else {
                                try await beforeDeadline(operationDeadline) { try await Task.sleep(for: .seconds(delay)) }
                            }
                        }
                        // A wait sends no input. Recheck the same state directly, retaining playback measurements.
                        if branch.next == stateID, observation.nextObservationSeconds != nil {
                            try checkpoint(.observing)
                            after = Date()
                            continue
                        }
                    }
                    pending = branch
                    pendingEvidence = evidence
                    try checkpoint(.verifying, branch: branch.id)
                    after = Date()
                    continue
                }
            }
            onStep(.init(id: UUID(), number: number, action: branch.next == "$stop" ? "Stopped at a workflow condition" : "Checked the current screen",
                detail: "Observed: \(observation.evidence)\nMatched: \(branch.command == nil ? branch.condition : branch.expected)", capturedAt: frame.capturedAt,
                decisionSource: source == .llm ? "Selected LLM" : source.rawValue, accountCheck: account, failureCheck: failure))
            try checkAvailability(deadline: operationDeadline)
            if branch.next == "$stop" { throw PhonePromptPlanningError.needsClarification(branch.condition) }
            let cursorMoved = cursor.map { $0.step.id.rawValue != phase.id } ?? false
            if branch.next == "$done" || cursorMoved {
                if !cursorMoved, var active = cursor {
                    if active.step.id == .account,
                       account?.outcome != .matches && !(state.accountPicker == true && verifiedDropdownAccount?.outcome == .matches) {
                        throw PhoneTransactionError.uncertain
                    }
                    if active.step.id == .consume, active.script.usesVideo, !sawReplay { throw PhoneTransactionError.uncertain }
                    if active.step.id == .consume { resumes = 0 }
                    if active.step.id == .prepareSubmission { try recordSubmission(.preparing) }
                    if active.step.id == .verifySubmission { try recordSubmission(.confirmed) }
                    try active.finishStep()
                    cursor = active
                    metrics.completedWatches = active.itemsCompleted
                    if phase.id == "open", active.script.usesVideo, metrics.firstAcceptedVideoSeconds == nil {
                        metrics.firstAcceptedVideoSeconds = Date().timeIntervalSince(startedAt)
                    }
                    try onScriptCheckpoint(active.checkpoint)
                    onScriptProgress(active.progress)
                }
                let finished = cursor?.isComplete ?? (phaseIndex + 1 == plan.phases.count)
                if finished {
                    if workflow == .clearHomeScreen {
                        guard observation.state == .home, Self.hasCleanupSweep(steps) else { throw PhoneTransactionError.uncertain }
                    }
                    try checkpoint(.completed, branch: branch.id)
                    return cursor.map { "Verified \($0.itemsCompleted) item(s). Workflow completed." } ?? "Workflow completed and verified."
                }
                if let cursor {
                    guard let next = plan.phases.firstIndex(where: { $0.id == cursor.step.id.rawValue }) else { throw PhoneTransactionError.invalidPlan }
                    phaseIndex = next
                } else { phaseIndex += 1 }
                verifiedDropdownAccount = nil
                stateID = plan.phases[phaseIndex].entry
                visits = [:]
                recoveryAttempts = [:]
                phaseVisits = 0
                phaseStarted = ContinuousClock.now
                if cursor?.step.id == .consume { advanceVerified = false }
                playback.reset()
                playbackSamples.removeAll()
                sampledIdentity = []
                visualPlayback.reset()
                dwell.reset()
                sawReplay = false
            } else { stateID = branch.next }
            if let next = plan.phases[phaseIndex].states.first(where: { $0.id == stateID }) {
                let nextQuestion = PhoneTransactionQuestion.branch(phase: plan.phases[phaseIndex].id, state: next, evidence: "")
                let hasDecision = observation.semanticDecisions?.contains { $0.answer(for: nextQuestion, frameID: frame.id) != nil } == true
                let legacyReuse = verified && upcoming.map { $0 == (phaseIndex, stateID) } == true && (next.check == nil || next.check == .query)
                if hasDecision || legacyReuse { reused = (frame, observation, text) }
            }
            try checkpoint(.observing)
            after = Date()
        }
        throw PhoneVisionError.limitReached
    }

    /// Tight, direct interactive loop: observe live frame, execute action batch, wait for fresh post-action frame.
    /// In `fastDirectLoop` mode, skips blocking OCR pre-passes, animation-driven aborts, and per-step UI/journal churn;
    /// chain-of-thought and timing go exclusively to the off-main-thread `onThought` sink.
    private func runInteractive(
        goal: String,
        persona: PersonaProfile?,
        interact: @escaping (String, PhoneAppSnapshot, [PhoneVisionStep]) async throws -> PhoneInteractionDecision,
        onTransactionPlan: (PhoneTransactionPlan) throws -> Void,
        onTransactionCheckpoint: (PhoneTransactionCheckpoint) throws -> Void,
        onMetrics: (PhoneRunMetrics) -> Void,
        onThought: (@Sendable (PhoneThoughtEntry.Kind, String) -> Void)? = nil,
        onActiveInput: (@MainActor (PhonePromptAction?) -> Void)? = nil,
        onProgress: @escaping @MainActor (String) -> Void,
        onStep: (PhoneVisionStep) -> Void
    ) async throws -> String {
        guard maximumSteps > 0, maximumDuration.isFinite, maximumDuration > 0 else { throw PhoneVisionError.limitReached }
        let route = control?.route()
        guard control == nil || route != nil else { throw PhoneVisionError.sourceChanged }
        var navigation: PhoneNavigation?
        var viewing = PhoneViewingRun(goal: goal, persona: persona)
        if let route, let intent = PhoneNavigation.Intent(goal) {
            navigation = PhoneNavigation(intent: intent, route: route)
        }
        // In fast direct mode, accept a live preview captured within the last 250ms immediately on turn 1.
        var after = fastDirectLoop ? Date().addingTimeInterval(-0.25) : Date()
        control?.setActive(true)
        defer { control?.setActive(false) }
        isRunning = true
        let deadline = ContinuousClock.now + .seconds(maximumDuration)
        sessionDeadline = deadline
        let started = Date()
        var metrics = PhoneRunMetrics()
        activeGoal = goal
        var currentGoal = goal
        var finishedCleanly = false
        defer {
            activeGoal = nil
            activeWatch = nil
            dispatchStarting = false
            onActiveInput?(nil)
            if finishedCleanly, let finishInteraction {
                finishInteraction()
            } else {
                endInteraction()
            }
            isRunning = false
            sessionDeadline = nil
            metrics.elapsedSeconds = Date().timeIntervalSince(started)
            if fastDirectLoop {
                let inputs = metrics.inputCount ?? 0
                let summary = String(format: "%.2fs total · %d turn%@ · %d input%@",
                                     metrics.elapsedSeconds,
                                     metrics.inspectionCalls, metrics.inspectionCalls == 1 ? "" : "s",
                                     inputs, inputs == 1 ? "" : "s")
                onThought?(.timing, summary)
            } else {
                onMetrics(metrics)
            }
        }
        try checkAvailability(deadline: deadline)
        if fastDirectLoop {
            onProgress("Working…")
        } else {
            // Persist the runtime's observe/finish states for existing journal recovery. Inputs
            // are recorded in dispatch checkpoints, never precompiled or replayed from this graph.
            try onTransactionPlan(.init(version: 1, phases: [.init(id: "interactive", entry: "observe", states: [
                .init(id: "observe", maximumVisits: 60, branches: [
                    .init(id: "continue", condition: "The goal requires another observed interaction", command: nil, expected: "", next: "observe"),
                    .init(id: "done", condition: "The requested result is visibly verified", command: nil, expected: "", next: "$done")
                ])
            ])]))
        }
        var source: String?
        var used = Set<UUID>()
        var history: [PhoneVisionStep] = []
        var pending: Int?
        var dispatchedAt: Date?
        var lastFailure: PhonePromptAction?
        var recoveries = 0
        var postInputFrame: PhoneScreenFrame?
        var uncertain = 0
        var invalidations = 0
        var retriedDecision = false
        var advanceVetoes = 0
        var staleReplies = 0
        var previousInput: InputFingerprint?
        var previousPixels: [UInt8]?
        var repeatedInputs = 0
        func checkpoint(_ status: PhoneTransactionCheckpoint.Status, number: Int, input: String? = nil) throws {
            guard !fastDirectLoop else { return }
            try onTransactionCheckpoint(.init(phase: "interactive", state: "observe", branch: nil,
                status: status, input: input, visits: ["observe": number]))
        }
        // Timer starts and confirmations don't spend the input budget. Bound
        // both kinds of turn and reserve one final observation after input.
        let viewingBudget = viewing == nil ? 0 : 2 * maximumSteps
        var viewingTurns = 0
        turnLoop: for turn in 1...(maximumSteps + viewingBudget + 1) {
            let number = turn - viewingTurns
            guard number <= maximumSteps + 1 else { throw PhoneVisionError.limitReached }
            try checkAvailability(deadline: deadline)
            if let activeGoal, activeGoal != currentGoal {
                currentGoal = activeGoal
                navigation = nil
                // Never carry a pending timer or a prior persona search into a revised objective.
                viewing = PhoneViewingRun(goal: activeGoal.components(separatedBy: "\nUpdated instruction: ").last ?? activeGoal,
                                          persona: persona)
                if fastDirectLoop, let finishInteraction { finishInteraction() }
                else { endInteraction() }
                invalidations = 0
                retriedDecision = false
                advanceVetoes = 0
                staleReplies = 0
                after = Date()
                if !fastDirectLoop { onProgress("Checking the updated objective…") }
            }
            let turnGoal = currentGoal
            guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
            if !fastDirectLoop {
                onProgress(pending == nil ? "Inspecting the current app…" : "Checking the last action…")
            }
            if pending == nil { try checkpoint(.observing, number: number) }
            let captureStarted = Date()
            let frame = try await interactiveFrame(after: after, settlingFrom: postInputFrame, source: source,
                route: route, used: used, deadline: deadline)
            postInputFrame = nil
            source = frame.sourceID
            metrics.captureSeconds = (metrics.captureSeconds ?? 0) + Date().timeIntervalSince(captureStarted)
            used.insert(frame.id)
            if let index = pending, let before = history[index].beforeFrame {
                history[index].afterFrame = frame
                history[index].screenChanged = !PhoneScreenComparison.sameScreen(before.cgImage, frame.cgImage)
            }
            let watch = FrameWatch()
            activeWatch = watch
            // Local navigation depends on exact geometry. Keep it under the live
            // scene watch even when general video turns use the direct loop.
            let watchingScene = !fastDirectLoop || navigation != nil
            var watchingAdvance = false
            if watchingScene {
                control?.watch(frame) { watch.invalidate() }
            }
            defer {
                activeWatch = nil
                if watchingScene || watchingAdvance { control?.unwatch() }
            }
            guard turnGoal == activeGoal else { continue }
            var preparedFrame = false
            if navigation == nil && !fastDirectLoop {
                try prepareInteraction?(frame, history)
                preparedFrame = true
            }
            let evidenceStarted = Date()
            var snapshot = PhoneAppSnapshot(frame: frame)
            // Skip blocking OCR pre-pass on direct model turns; only run OCR when local navigation is active.
            if let introspect, (!fastDirectLoop || navigation != nil) {
                do {
                    snapshot = try await beforeDeadline(min(deadline, .now + .milliseconds(350))) { try await introspect(frame) }
                } catch is CancellationError { throw CancellationError() }
                catch { /* Optional local/runner evidence must not block screenshot-only operation. */ }
            }
            try checkAvailability(deadline: deadline)
            guard snapshot.frame == frame, snapshot.frame.sourceID == frame.sourceID else { throw PhoneVisionError.staleFrame }
            snapshot.persona = persona
            if navigation == nil {
                snapshot.viewingContext = viewing?.context
                if retriedDecision, let context = snapshot.viewingContext {
                    snapshot.viewingContext = context + "\nThe previous format was invalid. For a playing clip use kind=view, actions=[], video={creator,caption,progress,relevant}. Use wait only for loading (0.25 to 3 seconds)."
                }
            }
            let prior = history
            let observed = snapshot
            metrics.evidenceSeconds = (metrics.evidenceSeconds ?? 0) + Date().timeIntervalSince(evidenceStarted)
            let outstanding = pending.map { history[$0] }
            let candidate = try await navigation?.propose(observed, pending: outstanding, priorChecks: uncertain)
            guard turnGoal == activeGoal else { continue }
            let result: PhoneInteractionDecision
            if let candidate {
                metrics.localDecisions = (metrics.localDecisions ?? 0) + 1
                result = candidate
            } else {
                // An unreadable frame doesn't relinquish the current navigation
                // operation. The model grounds this turn, never a second button press.
                let instruction = navigation?.intent.destination.goal ?? turnGoal
                let modelStarted = Date()
                do {
                    if watch.invalidated { throw ScreenChanged() }
                    metrics.inspectionCalls += 1
                    defer { metrics.modelSeconds += Date().timeIntervalSince(modelStarted) }
                    if let navigation, navigation.intent.destination.isVideoStep, let inspect {
                        let video = try await beforeDeadline(deadline, watch: watch) { try await inspect(frame) }
                        guard let action = try await navigation.propose(observed, pending: outstanding,
                                priorChecks: uncertain, inspection: video) else {
                            throw PhoneVisionError.invalidDecision("The video could not be identified.")
                        }
                        result = action
                    } else {
                        if !preparedFrame { try prepareInteraction?(frame, history) }
                        let reply = try await beforeDeadline(deadline, watch: watch) {
                            try await interact(instruction, observed, prior)
                        }
                        guard reply.frameID == frame.id else { throw PhoneVisionError.staleFrame }
                        let proposed = try reply.forCurrentScreen(goal: turnGoal, history: prior)
                        _ = try proposed.decision.validated()
                        if PhoneInteractionDecision.isScreenDescription(turnGoal) || PhoneInteractionDecision.isNavigationQuestion(turnGoal),
                           case .action = proposed.decision {
                            throw PhoneVisionError.invalidDecision("A screen question cannot send input.")
                        }
                        if let navigation {
                            guard let action = try await navigation.propose(observed, pending: outstanding,
                                    priorChecks: uncertain, model: proposed) else {
                                throw PhoneVisionError.invalidDecision("The screen could not be resolved for navigation.")
                            }
                            result = action
                        } else {
                            result = proposed
                        }
                    }
                } catch PhoneVisionError.staleFrame where fastDirectLoop && route != nil {
                    // A late planner reply belongs to an old image. Discard its
                    // pending context, retaining any input still awaiting verification.
                    try checkAvailability(deadline: deadline)
                    guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
                    guard staleReplies < 1 else { throw PhoneVisionError.staleFrame }
                    staleReplies += 1
                    metrics.staleDecisions = (metrics.staleDecisions ?? 0) + 1
                    endInteraction()
                    after = Date()
                    continue
                } catch PhoneVisionError.invalidDecision where fastDirectLoop {
                    // Only retry the planner, before dispatch. No input from a
                    // rejected reply can be sent or appended to the history.
                    try Task.checkCancellation()
                    guard !retriedDecision, number < maximumSteps else {
                        if navigation == nil, let viewing {
                            throw PhoneVisionError.invalidDecision("I couldn’t verify the player or its next action. \(viewing.progress)")
                        }
                        throw PhoneVisionError.invalidDecision("I couldn’t identify a valid next action on this screen.")
                    }
                    retriedDecision = true
                    endInteraction()
                    after = Date()
                    continue
                } catch is ScreenChanged {
                    try Task.checkCancellation()
                    endInteraction()
                    if activeGoal != turnGoal { continue }
                    invalidations += 1
                    metrics.staleDecisions = (metrics.staleDecisions ?? 0) + 1
                    guard invalidations <= 2 else { throw PhoneVisionError.staleFrame }
                    after = Date()
                    continue
                }
            }
            metrics.elapsedSeconds = Date().timeIntervalSince(started)
            if !fastDirectLoop { onMetrics(metrics) }
            try checkAvailability(deadline: deadline)
            guard activeGoal == turnGoal else { continue }
            try checkFrameAge(frame)
            guard result.frameID == frame.id else { throw PhoneVisionError.staleFrame }
            staleReplies = 0
            var decision = try result.decision.validated()
            retriedDecision = false
            if let thought = result.thought, !thought.isEmpty {
                onThought?(.reasoning, thought)
            }
            if watchingScene {
                var current = !watch.invalidated
                if current, let isCurrent {
                    current = try await beforeDeadline(min(deadline, .now + .seconds(2))) {
                        try await isCurrent(observed)
                    }
                }
                guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
                guard activeGoal == turnGoal else { continue }
                if case .action(let input, _) = decision, let control {
                    if current, pending == nil, navigation?.intent.destination == .nextVideo,
                       input == .swipe(.up), result.observation.video?.identity.isEmpty == false {
                        // The capture service still requires stable controls and
                        // uninterrupted playback on the original phone.
                        _ = control.permitsMotion(frame, input)
                    }
                    if !current, !watch.invalidated, case .tap = input, pending == nil,
                       result.observation.state == .foregroundApp {
                        current = control.permitsMotion(frame, input)
                    }
                    current = current && control.targetIsCurrent(frame, input)
                }
                try checkAvailability(deadline: deadline)
                if !current || watch.invalidated {
                    metrics.staleDecisions = (metrics.staleDecisions ?? 0) + 1
                    endInteraction()
                    invalidations += 1
                    guard invalidations <= 2 else {
                        throw PhonePromptPlanningError.needsClarification("The phone’s screen kept changing before the action. Check the current app and try again.")
                    }
                    onProgress("The screen changed. Checking the current app again…")
                    after = Date()
                    continue
                }
                invalidations = 0
            }
            try await navigation?.commit(result, snapshot: observed)
            guard activeGoal == turnGoal else { continue }
            guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
            guard !watch.invalidated else { throw PhoneVisionError.staleFrame }

            var failedAction: PhonePromptAction?
            if result.isDirect {
                // Direct Skydive-style mode: the new screenshot IS the ground truth; no mandatory
                // previousEffect verification handshake.
                if let index = pending {
                    if let dispatchedAt {
                        metrics.verifiedInputSeconds = (metrics.verifiedInputSeconds ?? []) + [Date().timeIntervalSince(dispatchedAt)]
                    }
                    if metrics.firstVerifiedInputSeconds == nil {
                        metrics.firstVerifiedInputSeconds = Date().timeIntervalSince(started)
                    }
                    history[index].observedEffect = "observed"
                    lastFailure = nil
                    pending = nil
                    uncertain = 0
                }
            } else if let index = pending {
                switch result.previousEffect {
                case .none:
                    throw PhoneVisionError.invalidDecision("The previous input still needs an observed outcome.")
                case .uncertain:
                    uncertain += 1
                    if case .needsInput(let message) = decision { throw PhonePromptPlanningError.needsClarification(message) }
                    guard case .wait(let seconds, _) = decision, uncertain < 3 else {
                        if history[index].input == .press(.assistiveTouch) {
                            throw PhonePromptPlanningError.needsClarification("I couldn’t verify Home or the menu. Check Button 2 under AssistiveTouch → Devices on this iPhone.")
                        }
                        throw PhonePromptPlanningError.needsClarification("The last action's effect is still uncertain. " + result.effectEvidence)
                    }
                    if !fastDirectLoop { onProgress(result.effectEvidence) }
                    let delay = max(0, seconds - Date().timeIntervalSince(frame.capturedAt))
                    do { try await beforeDeadline(deadline, watch: watch) { try await Task.sleep(for: .seconds(delay)) } }
                    catch is ScreenChanged { /* Observe the new screen or instruction immediately. */ }
                    after = Date()
                    continue
                case .succeeded, .failed:
                    if result.previousEffect == .failed {
                        failedAction = history[index].input
                        lastFailure = failedAction
                        metrics.recoveryCount = (metrics.recoveryCount ?? 0) + 1
                    } else {
                        lastFailure = nil
                        recoveries = 0
                        if let dispatchedAt {
                            metrics.verifiedInputSeconds = (metrics.verifiedInputSeconds ?? []) + [Date().timeIntervalSince(dispatchedAt)]
                        }
                    }
                    if result.previousEffect == .succeeded, metrics.firstVerifiedInputSeconds == nil {
                        metrics.firstVerifiedInputSeconds = Date().timeIntervalSince(started)
                    }
                    history[index].observedEffect = "\(result.previousEffect.rawValue): \(result.effectEvidence)"
                    if !fastDirectLoop { onStep(history[index]) }
                    try checkpoint(.observing, number: number)
                    pending = nil
                    uncertain = 0
                }
            } else if result.previousEffect != .none {
                throw PhoneVisionError.invalidDecision("There is no pending input to verify.")
            }

            let previousViewing = viewing
            func recheckPlayer() throws {
                // No gesture has started. Keep the elapsed timer, without
                // crediting it twice or reporting a swipe to the next turn.
                viewing = previousViewing
                advanceVetoes += 1
                metrics.staleDecisions = (metrics.staleDecisions ?? 0) + 1
                guard advanceVetoes <= 2 else {
                    throw PhoneVisionError.unavailable("I couldn’t confirm the same video was still open. I stopped before swiping.")
                }
                after = Date()
            }
            var inputFrame = frame
            if navigation == nil, let outcome = try viewing?.assess(result, frame: frame) {
                switch outcome {
                case .proceed: break
                case .observeAgain:
                    if let viewing, viewing.count != previousViewing?.count {
                        viewingTurns += 1
                        onProgress(viewing.progress)
                    }
                    after = Date()
                    continue
                case .advance(let action):
                    // The confirmation itself grounds the next gesture. Check a live
                    // frame for intervening navigation before using the normal HID path.
                    if let control {
                        let live = try await interactiveFrame(after: Date(), settlingFrom: nil, source: source,
                            route: route, used: used, deadline: deadline)
                        used.insert(live.id)
                        guard activeGoal == turnGoal else { continue }
                        let current = try await playerStillVisible(result, from: frame, on: live, deadline: deadline)
                        guard control.route() == route else { throw PhoneVisionError.sourceChanged }
                        guard activeGoal == turnGoal else { continue }
                        guard current else {
                            try recheckPlayer()
                            continue
                        }
                        inputFrame = live
                        watchingAdvance = true
                        if control.playerIsCurrent == nil {
                            control.watch(live) { watch.invalidate() }
                            _ = control.permitsMotion(live, action)
                        }
                    }
                    metrics.localDecisions = (metrics.localDecisions ?? 0) + 1
                    decision = .action(action, reason: "Swipe up once to the next video.")
                    onProgress(result.unrelatedClip ? "Skipping an unrelated video…" : "Moving to the next video…")
                case .watch(let seconds):
                    guard let viewing else { throw PhoneVisionError.invalidDecision("Missing viewing objective.") }
                    viewingTurns += 1
                    let remaining = ContinuousClock.now.duration(to: deadline)
                    guard remaining > .seconds(seconds) else {
                        throw PhoneVisionError.unavailable("Not enough time left for another viewing interval. \(viewing.progress)")
                    }
                    onProgress("Watching video \(viewing.count + 1) for \(seconds.formatted())s…")
                    // Keep the input channel idle. A changing movie is expected.
                    // Cancellation and steering still interrupt this timer, and
                    // the next observation must be newer than its completion.
                    if watchingScene { control?.unwatch() }
                    do {
                        try await beforeDeadline(deadline, watch: watch) { [self] in
                            let end = ContinuousClock.now + .seconds(seconds)
                            while ContinuousClock.now < end {
                                try checkAvailability(deadline: deadline)
                                guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
                                try await Task.sleep(until: min(end, .now + .seconds(1)), clock: .continuous)
                            }
                        }
                    } catch is ScreenChanged { /* Apply the updated instruction on a new frame. */ }
                    after = Date()
                    continue
                }
            }
            switch decision {
            case .view:
                throw PhoneVisionError.invalidDecision("Timed viewing requires a video viewing objective.")
            case .finished(let message):
                guard failedAction == nil, lastFailure == nil else { throw PhoneVisionError.invalidDecision("A failed action cannot establish completion.") }
                if navigation?.intent.resumeTask == true {
                    navigation = nil
                    if !fastDirectLoop {
                        endInteraction()
                        onProgress("Navigation verified. Continuing the objective…")
                    }
                    after = Date()
                    continue
                }
                if !PhoneInteractionDecision.isNavigationQuestion(turnGoal),
                   !PhoneInteractionDecision.isScreenDescription(turnGoal),
                   PhoneViewingRun.reportsIncomplete(message) {
                    throw PhoneVisionError.unavailable(message)
                }
                try checkpoint(.completed, number: number)
                finishedCleanly = true
                return message
            case .needsInput(let message):
                throw PhonePromptPlanningError.needsClarification(message)
            case .wait(let seconds, let reason):
                if !fastDirectLoop { onProgress(reason) }
                onThought?(.action, "Wait \(String(format: "%.1fs", seconds))")
                let capped = fastDirectLoop ? min(seconds, 1.5) : seconds
                let delay = max(0, capped - Date().timeIntervalSince(frame.capturedAt))
                if delay > 0 {
                    do { try await beforeDeadline(deadline, watch: watch) { try await Task.sleep(for: .seconds(delay)) } }
                    catch is ScreenChanged { /* Observe the new screen or instruction immediately. */ }
                }
            case .action(let primaryAction, let reason):
                guard number <= maximumSteps else { throw PhoneVisionError.limitReached }
                if !result.isDirect {
                    guard !result.expectedChange.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          result.expectedChange.count <= 300 else {
                        throw PhoneVisionError.invalidDecision("The input has no expected visible effect.")
                    }
                    if let lastFailure, Self.similarInput(.action(lastFailure), .action(primaryAction)) {
                        if case .tap = primaryAction, recoveries == 0, number < maximumSteps {
                            recoveries += 1
                            endInteraction()
                            onProgress("That tap missed. Checking another route…")
                            after = Date()
                            continue
                        }
                        throw PhonePromptPlanningError.needsClarification("The previous action failed and no different route was verified. " + result.effectEvidence)
                    }
                }
                let batch = result.actions.isEmpty ? [primaryAction] : result.actions
                let dispatchFrame = inputFrame
                let verifyTarget = watchingScene || watchingAdvance
                let advance = watchingAdvance
                guard !advance || batch == [.swipe(.up)] else {
                    throw PhoneVisionError.invalidDecision("A video advance requires a single upward swipe.")
                }
                let batchFingerprint: InputFingerprint = batch.count == 1 ? .action(batch[0]) : .batch(batch)
                var nextInput = previousInput, nextPixels = previousPixels, nextRepeated = repeatedInputs
                try checkRepeatedInput(batchFingerprint, pixels: PhoneScreenComparison.screenFingerprint(dispatchFrame.cgImage),
                    previousInput: &nextInput, previousPixels: &nextPixels, repeatedInputs: &nextRepeated,
                    limit: result.isDirect ? 5 : 3)
                let dispatch = interactiveInput?.perform ?? perform
                let controller = control
                let startedInput = Date()
                for (batchIndex, action) in batch.enumerated() {
                    if batchIndex > 0 {
                        let gap = Self.interBatchGap(after: batch[batchIndex - 1], before: action)
                        if gap > .zero {
                            try await beforeDeadline(deadline) { try await Task.sleep(for: gap) }
                        }
                    }
                    try checkAvailability(deadline: deadline)
                    if batchIndex == 0 { try checkFrameAge(dispatchFrame) }
                    var step = PhoneVisionStep(id: UUID(), number: history.count + 1, action: description(of: action),
                        detail: reason, capturedAt: dispatchFrame.capturedAt, input: action,
                        beforeFrame: batchIndex == 0 ? dispatchFrame : nil,
                        pageState: result.observation.state.rawValue,
                        decisionSource: candidate != nil || watchingAdvance ? "Local navigation" : "Agent")
                    step.expectedChange = result.expectedChange.isEmpty ? nil : result.expectedChange
                    step.progressNote = result.observation.evidence
                    if !fastDirectLoop { onStep(step) }
                    if batchIndex == 0 {
                        try checkpoint(.dispatching, number: number, input: action.modelInputDescription)
                    }
                    dispatchStarting = true
                    let actionDescription = step.action
                    let sent = try await beforeDeadline(deadline) { [self] in
                        guard controller?.route() == route else { throw PhoneVisionError.sourceChanged }
                        guard activeGoal == turnGoal else { throw PhoneVisionError.staleFrame }
                        if advance, let playerIsCurrent = controller?.playerIsCurrent {
                            guard !watch.invalidated, playerIsCurrent(dispatchFrame) else { return false }
                        } else if watch.invalidated || (verifyTarget && batchIndex == 0 &&
                            controller?.targetIsCurrent(dispatchFrame, action) == false) {
                            if advance { return false }
                            throw PhoneVisionError.staleFrame
                        }
                        if verifyTarget { controller?.unwatch() }
                        onThought?(.action, actionDescription)
                        onActiveInput?(action)
                        dispatchStarting = false
                        try await dispatch(action)
                        return true
                    }
                    // A thrown dispatch may have reached the phone. Only an
                    // explicit pre-dispatch veto above is safe to re-observe.
                    guard sent else {
                        dispatchStarting = false
                        try recheckPlayer()
                        continue turnLoop
                    }
                    if metrics.firstInputSeconds == nil { metrics.firstInputSeconds = startedInput.timeIntervalSince(started) }
                    history.append(step)
                    pending = history.count - 1
                    advanceVetoes = 0
                    if navigation == nil { viewing?.sent(action, surface: result.contentSurface) }
                    metrics.inputCount = (metrics.inputCount ?? 0) + 1
                }
                (previousInput, previousPixels, repeatedInputs) = (nextInput, nextPixels, nextRepeated)
                onActiveInput?(nil)
                dispatchedAt = startedInput
                metrics.dispatchSeconds = (metrics.dispatchSeconds ?? 0) + Date().timeIntervalSince(startedInput)
                postInputFrame = dispatchFrame
                // The capture must be newer than completion of input, including HID typing.
                after = Date()
                try checkpoint(.verifying, number: number, input: batch.last?.modelInputDescription)
                // Keep only the last two before/after image pairs; text outcomes stay available.
                for index in history.indices.dropLast(2) {
                    history[index].beforeFrame = nil
                    history[index].afterFrame = nil
                }
                continue
            }
            after = Date()
        }
        throw PhoneVisionError.limitReached
    }

    /// Re-request only the observation. In particular, an overdue post-input
    /// frame must never lead to a second HID dispatch. Retain the settling
    /// reference, deadline and original USB/Bluetooth binding across retries.
    private func interactiveFrame(after: Date, settlingFrom before: PhoneScreenFrame?, source: String?,
                                  route: PhoneControlRoute?, used: Set<UUID>,
                                  deadline: ContinuousClock.Instant) async throws -> PhoneScreenFrame {
        var barrier = after
        var retries = 0
        while true {
            try checkAvailability(deadline: deadline)
            guard control?.route() == route else { throw PhoneVisionError.sourceChanged }
            let requestedAfter = barrier
            do {
                let frame = try await beforeDeadline(deadline) { [self] in
                    if let before, let interactiveInput {
                        return try await interactiveInput.captureAfterInput(requestedAfter, before)
                    }
                    return try await capture(requestedAfter)
                }
                guard control?.route() == route, route == nil || frame.sourceID == route?.sourceID,
                      source == nil || frame.sourceID == source else { throw PhoneVisionError.sourceChanged }
                try validate(frame: frame, after: requestedAfter, sourceID: source, usedIDs: used)
                return frame
            } catch PhoneVisionError.staleFrame where route != nil && retries < 2 {
                // Discard duplicate or pre-barrier frames, even if pixels match.
            } catch PhoneScreenCaptureError.frameTimedOut where route != nil && retries == 0 {
                // The capture service already waited for a full frame timeout.
            }
            retries += 1
            barrier = max(barrier, Date())
        }
    }

    private func playerStillVisible(_ result: PhoneInteractionDecision, from confirmed: PhoneScreenFrame,
                                    on live: PhoneScreenFrame, deadline: ContinuousClock.Instant) async throws -> Bool {
        guard confirmed.pixelWidth == live.pixelWidth, confirmed.pixelHeight == live.pixelHeight,
              case .view(_, let creator, let caption) = result.decision else { return false }
        if PhoneInteractionIndex.playerContinues(confirmed.cgImage, live.cgImage) { return true }
        // A scene cut is normal during playback. Check the stable, lower-left
        // metadata on the live frame rather than trusting moving pixels.
        guard let introspect else { return false }
        let snapshot = try await beforeDeadline(deadline) { try await introspect(live) }
        guard snapshot.frame.id == live.id, snapshot.frame.sourceID == live.sourceID else {
            throw PhoneVisionError.staleFrame
        }
        return PhoneInteractionIndex.matchesMetadata(snapshot.text, creator: creator, caption: caption)
    }

    private static func interBatchGap(after previous: PhonePromptAction, before next: PhonePromptAction) -> Duration {
        switch (previous, next) {
        case (.tap, .typeText), (.doubleTap, .typeText), (.tap, .press(.selectAll)):
            return .milliseconds(45)
        case (.press(.selectAll), .typeText), (.press(.addressBar), .typeText):
            return .milliseconds(25)
        case (.typeText, .press(.enter)), (.typeText, .press(.search)):
            return .zero
        default:
            return .milliseconds(30)
        }
    }

    static func observationDelay(_ observation: PhoneScreenObservation, capturedAt: Date, fallback: Double, now: Date = Date()) -> Double {
        guard let suggested = observation.nextObservationSeconds, suggested.isFinite, (0.25...10).contains(suggested) else { return fallback }
        let limit = observation.video?.playing == true ? 10.0 : 3.0
        return max(0, min(suggested, limit) - max(0, now.timeIntervalSince(capturedAt)))
    }

    static let maximumRestarts = 2
    static let maximumResumes = 4
    static let maximumDismissals = 4

    /// Failure modes the runner reads from its own state and the structured observation instead of asking the LLM.
    static func runnerFailure(step: WarmUpScript.StepID, observation: PhoneScreenObservation, duration: Int?, limit: Int?) -> String? {
        guard step == .consume else { return nil }
        if [.home, .homeEditing, .appSwitcher, .spotlight].contains(observation.state) { return "navigated-away" }
        if let duration, let limit, duration > limit { return "too-long" }
        return observation.video?.playing == false ? "paused" : nil
    }

    /// Track pixel changes for diagnostics and bounded missed-tap recovery, never as semantic proof.
    static func changesScreen(_ command: PhoneTransactionPlan.Command, check: PhoneTransactionPlan.State.Check?) -> Bool {
        guard check.map({ [.like, .follow, .playback].contains($0) }) != true else { return false }
        switch command.kind {
        case .tap, .doubleTap, .longPress: return true
        case .press: return ["enter", "search", "escape", "appSwitcher", "assistiveTouch"].contains(command.value)
        default: return false
        }
    }

    /// The branch a like/follow state must take according to Codex's structured video fields, if reported.
    static func engagementBranch(check: PhoneTransactionPlan.State.Check?, video: PhoneScreenObservation.Video?) -> String? {
        switch check {
        case .like: video?.liked.map { $0 ? "liked" : "unliked" }
        case .follow: video?.followButtonVisible.map { $0 ? "available" : "following" }
        default: nil
        }
    }

    private func checkAvailability(deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw expired() }
        if let reason = blockedReason() { throw PhoneVisionError.unavailable(reason) }
    }

    /// The whole session's time running out is a normal end for a watch session; a step budget running out is not.
    private func expired() -> PhoneVisionError {
        sessionDeadline.map { ContinuousClock.now >= $0 } == true ? .sessionTimeUp : .limitReached
    }

    private func validate(frame: PhoneScreenFrame, after: Date, sourceID: String?, usedIDs: Set<UUID>) throws {
        guard frame.capturedAt.timeIntervalSinceReferenceDate.isFinite,
              frame.capturedAt > after, !usedIDs.contains(frame.id) else {
            throw PhoneVisionError.staleFrame
        }
        try checkFrameAge(frame)
        if let sourceID, frame.sourceID != sourceID { throw PhoneVisionError.sourceChanged }
        guard !frame.sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...8_192).contains(frame.pixelWidth), (1...8_192).contains(frame.pixelHeight),
              frame.pixelWidth * frame.pixelHeight <= 32_000_000,
              frame.pixelWidth == frame.cgImage.width, frame.pixelHeight == frame.cgImage.height,
              !frame.jpegData.isEmpty, frame.jpegData.count <= 10_000_000,
              let imageSource = CGImageSourceCreateWithData(frame.jpegData as CFData, nil),
              CGImageSourceGetStatusAtIndex(imageSource, 0) == .statusComplete else {
            throw PhoneVisionError.unavailable("The iPhone screen image was invalid. Reconnect its USB screen and try again.")
        }
    }

    private func checkFrameAge(_ frame: PhoneScreenFrame) throws {
        let age = Date().timeIntervalSince(frame.capturedAt)
        guard age.isFinite, age >= -5, age <= 120 else { throw PhoneVisionError.staleFrame }
    }

    private enum InputFingerprint: Equatable {
        case action(PhonePromptAction)
        case batch([PhonePromptAction])
        case wait
    }

    static func hasCleanupSweep(_ steps: [PhoneVisionStep]) -> Bool {
        var left = false, right = false
        for step in steps.reversed() {
            switch step.input {
            case .swipe(.left): left = true
            case .swipe(.right): right = true
            case .drag(let x, let y, let endX, let endY),
                 .timedDrag(let x, let y, let endX, let endY, _, _, _):
                guard abs(endY - y) < 0.15, abs(endX - x) > 0.3 else { return false }
                if endX < x { left = true } else { right = true }
            default: return false
            }
            guard step.afterFrame != nil || step.screenChanged != nil else { return false }
            if left && right { return true }
        }
        return false
    }

    private func checkRepeatedInput(_ input: InputFingerprint, pixels: [UInt8],
                                    previousInput: inout InputFingerprint?, previousPixels: inout [UInt8]?,
                                    repeatedInputs: inout Int, limit: Int = 3) throws {
        if let previousInput, Self.similarInput(previousInput, input),
           let previousPixels, PhoneScreenComparison.sameScreen(previousPixels, pixels) {
            repeatedInputs += 1
        } else {
            repeatedInputs = 1
        }
        previousInput = input
        previousPixels = pixels
        guard repeatedInputs < limit else {
            throw PhoneVisionError.unavailable("The same action didn’t change the phone’s screen. Check the connection and screen before trying again.")
        }
    }

    private static func similarInput(_ lhs: InputFingerprint, _ rhs: InputFingerprint) -> Bool {
        switch (lhs, rhs) {
        case (.action(.tap(let x, let y)), .action(.tap(let a, let b))):
            return abs(x - a) <= 0.035 && abs(y - b) <= 0.035
        default: return lhs == rhs
        }
    }

    /// Only a veto. Similar pixels never establish that a requested action succeeded.
    static func screenStillMatches(_ frame: PhoneScreenFrame, sourceID: String, image: CGImage,
                                   capturedAt: Date, now: Date = Date()) throws -> Bool {
        guard sourceID == frame.sourceID else { throw PhoneVisionError.sourceChanged }
        guard capturedAt >= frame.capturedAt, (-0.1...3).contains(now.timeIntervalSince(capturedAt)) else {
            throw PhoneVisionError.staleFrame
        }
        guard image.width == frame.pixelWidth, image.height == frame.pixelHeight else { return false }
        if image === frame.cgImage { return true }
        let before = PhoneScreenComparison.screenFingerprint(frame.cgImage)
        let latest = PhoneScreenComparison.screenFingerprint(image)
        // Ignore system chrome and small animations. A large change is a reason
        // to inspect again, never a reason to guess where the target moved.
        return !PhoneScreenComparison.sceneChanged(before, latest)
    }

    private func description(of action: PhonePromptAction) -> String {
        switch action {
        case .home: "Go Home"
        case .tap(let x, let y): "Tap at \(Int(x * 100))%, \(Int(y * 100))%"
        case .swipe(let direction): "Swipe \(direction.rawValue)"
        case .drag(let x1, let y1, let x2, let y2): "Drag from \(Int(x1 * 100))%, \(Int(y1 * 100))% to \(Int(x2 * 100))%, \(Int(y2 * 100))%"
        case .typeText: "Type text"
        case .doubleTap(let x, let y): "Double tap at \(Int(x * 100))%, \(Int(y * 100))%"
        case .longPress(let x, let y, let seconds): "Long press at \(Int(x * 100))%, \(Int(y * 100))% for \(seconds)s"
        case .timedDrag(let x, let y, let endX, let endY, let duration, let press, let hold):
            "Drag \(Int(x * 100))%, \(Int(y * 100))% → \(Int(endX * 100))%, \(Int(endY * 100))% (\(duration)s, holds \(press)s/\(hold)s)"
        case .press(let key): "Press \(key.rawValue)"
        case .openApp(let name): "Open \(name)"
        case .search: "Search"
        }
    }

    private func beforeDeadline<Value: Sendable>(
        _ deadline: ContinuousClock.Instant, watch: FrameWatch? = nil,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let pending = PendingResult<Value>()
        if let watch {
            guard !watch.invalidated else { throw ScreenChanged() }
            watch.interrupt = { pending.finish(.failure(ScreenChanged())) }
        }
        defer { watch?.interrupt = nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw expired() }
            return try await withCheckedThrowingContinuation { continuation in
                pending.continuation = continuation
                pending.operation = Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        let value = try await operation()
                        try Task.checkCancellation()
                        pending.finish(.success(value))
                    } catch {
                        pending.finish(.failure(Task.isCancelled ? CancellationError() : error))
                    }
                }
                pending.timer = Task { @MainActor in
                    do {
                        try await Task.sleep(until: deadline, clock: .continuous)
                        pending.finish(.failure(self.expired()))
                    } catch { }
                }
            }
        } onCancel: {
            Task { @MainActor in pending.finish(.failure(CancellationError())) }
        }
    }

    @MainActor private final class PendingResult<Value: Sendable> {
        var continuation: CheckedContinuation<Value, Error>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?

        func finish(_ result: Result<Value, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            operation?.cancel()
            timer?.cancel()
            operation = nil
            timer = nil
            continuation.resume(with: result)
        }
    }
}
