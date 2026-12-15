import Foundation
import Observation
import os

enum DevicePromptStatus: String, Codable, Sendable {
    case queued, planning, running, completed, failed, cancelled, needsInput, needsReview

    var displayName: String {
        switch self {
        case .queued: "Queued"
        case .needsReview: "Needs review"
        case .planning: "Understanding…"
        case .running: "Running…"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Stopped"
        case .needsInput: "Needs clarification"
        }
    }

    var isActive: Bool { self == .planning || self == .running }
}

struct DevicePromptEntry: Identifiable, Sendable {
    struct Activity: Identifiable {
        let id: UUID
        var title: String
        var details: [String]
    }
    let id: UUID
    var prompt: String
    var status: DevicePromptStatus
    var message: String
    var steps: [PhoneVisionStep] = []
    var sentActions: [String] = []
    var workflow: DeviceWorkflow? = nil
    var scriptTitle: String? = nil
    var scriptProgress: String? = nil
    var createdAt = Date()
    var updatedAt = Date()
    var reviewedAt: Date? = nil
    var submission: PhoneSubmissionCheckpoint? = nil
    var scriptCheckpoint: WarmUpScriptCheckpoint? = nil
    var transactionPlan: PhoneTransactionPlan? = nil
    var transactionCheckpoint: PhoneTransactionCheckpoint? = nil
    var warmUpScript: WarmUpScript? = nil
    var testAppSwitcher = false
    var metrics: PhoneRunMetrics? = nil
    var persona: PersonaProfile? = nil
    var isAgentRequest: Bool { workflow == nil && warmUpScript == nil && !testAppSwitcher }

    /// Keep all evidence in the journal, but present an action and its verification as one activity.
    var activities: [Activity] {
        var result: [Activity] = []
        for step in steps {
            let check = step.action == "Checked the current screen" || step.action == "Screen condition not verified"
            let matched = step.detail.components(separatedBy: "\nMatched: ").dropFirst().first
            if check, let last = result.indices.last {
                if let matched { result[last].title = matched }
                if !step.detail.isEmpty, !result[last].details.contains(step.detail) { result[last].details.append(step.detail) }
            } else {
                let title = matched ?? step.action
                var details = step.detail.isEmpty ? [] : [step.detail]
                if let expected = step.expectedChange { details.append("Expected \(expected)") }
                if let observed = step.observedEffect { details.append(observed) }
                result.append(.init(id: step.id, title: title, details: details))
            }
        }
        return result
    }
}

@Observable @MainActor
final class DevicePromptSession {
    var draft = ""
    private(set) var entries: [DevicePromptEntry] = []
    private(set) var isRunning = false
    private(set) var queuePaused = false
    private(set) var persistenceError: String?
    private(set) var restartRequiresReview = false
    private var pendingReview: Bool { entries.contains { $0.status == .needsReview && $0.reviewedAt == nil } }
    var hasUnreviewedRuns: Bool { restartRequiresReview || pendingReview }
    var queueRequiresReview: Bool {
        if pendingReview { return true }
        guard restartRequiresReview, let next = entries.first(where: { $0.status == .queued }) else { return false }
        // A new objective starts from live pixels. The old flag protects interrupted
        // workflows only. Never clear it or retry the old request on the user's behalf.
        return !next.isAgentRequest && next.warmUpScript?.activity != .watch
    }
    var queuedCount: Int { entries.filter { $0.status == .queued }.count }
    var activeEntry: DevicePromptEntry? { entries.first { $0.status.isActive } }

    @ObservationIgnored let thoughtLog: PhoneThoughtBuffer
    @ObservationIgnored let activeRunID: OSAllocatedUnfairLock<UUID?>
    private(set) var activeInput: PhonePromptAction?

    @ObservationIgnored private let journal: DeviceRunJournal?
    @ObservationIgnored private var journalLoaded = true
    @ObservationIgnored private var retired = false

    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let blockedReason: () -> String?
    @ObservationIgnored private let visualRunner: PhoneVisualRunner?
    @ObservationIgnored private let visualBlockedReason: () -> String?
    @ObservationIgnored private let agentBlockedReason: () -> String?
    @ObservationIgnored private let onVisualStart: (() -> Void)?
    @ObservationIgnored private let onRetire: (() -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cancellationMessage = "Stopped. Input already sent to the phone cannot be undone."

    init(deviceName: String,
         deviceIdentifier: String? = nil,
         journal: DeviceRunJournal? = nil,
         thoughtLog: PhoneThoughtBuffer = PhoneThoughtBuffer(),
         activeRunID: OSAllocatedUnfairLock<UUID?> = OSAllocatedUnfairLock(initialState: nil),
         blockedReason: @escaping () -> String?,
         visualRunner: PhoneVisualRunner? = nil,
         visualBlockedReason: @escaping () -> String? = { nil },
         agentBlockedReason: @escaping () -> String? = { nil },
         onVisualStart: (() -> Void)? = nil,
         onRetire: (() -> Void)? = nil) {
        self.thoughtLog = thoughtLog
        self.activeRunID = activeRunID
        self.journal = journal ?? deviceIdentifier.map { DeviceRunJournal(deviceIdentifier: $0) }
        self.deviceName = deviceName
        self.blockedReason = blockedReason
        self.visualRunner = visualRunner
        self.visualBlockedReason = visualBlockedReason
        self.agentBlockedReason = agentBlockedReason
        self.onVisualStart = onVisualStart
        self.onRetire = onRetire
        do {
            let recovered = try self.journal?.loadForSession()
            entries = recovered?.entries ?? []
            restartRequiresReview = recovered?.requiresReview ?? false
            for index in entries.indices where entries[index].isAgentRequest &&
                (entries[index].status.isActive || entries[index].status == .needsReview) &&
                entries[index].transactionCheckpoint?.isMenuRequest == true &&
                entries[index].submission?.requiresReview != true {
                entries[index].status = .cancelled
                entries[index].message = "Navigation stopped before the result was confirmed."
            }
            for index in entries.indices where entries[index].status.isActive
                || ((entries[index].submission?.requiresReview == true || entries[index].transactionCheckpoint?.requiresReview == true) && entries[index].reviewedAt == nil) {
                entries[index].status = .needsReview
                entries[index].message = "Interrupted by an app restart. Check the phone before starting a new request; this run will not be retried."
                entries[index].updatedAt = Date()
            }
            queuePaused = queuedCount > 0 || entries.contains { $0.status == .needsReview && $0.reviewedAt == nil }
            try persist()
        } catch {
            journalLoaded = false
            persistenceError = error.localizedDescription
            queuePaused = true
        }
    }

    var unavailableReason: String? { blockedReason() }
    var canUseScreen: Bool { visualRunner != nil && visualBlockedReason() == nil }
    var screenUnavailableReason: String? {
        visualBlockedReason() ?? (visualRunner == nil ? "Connect a live phone screen before running an action." : nil)
    }

    var agentUnavailableReason: String? {
        if retired { return "This phone session has ended." }
        if pendingReview { return "An input is unconfirmed. See Settings → Automation." }
        return persistenceError ?? unavailableReason ?? agentBlockedReason() ?? screenUnavailableReason
    }

    /// Pin dictation to this run so a late final transcript cannot affect the next queued request.
    var steeringTarget: UUID? {
        guard isRunning, task?.isCancelled == false, let entry = activeEntry,
              entry.isAgentRequest,
              visualRunner?.canSteer == true, agentUnavailableReason == nil else { return nil }
        return entry.id
    }

    var canSteer: Bool { steeringTarget != nil }

    static func revisedGoal(_ goal: String, instruction: String) -> String? {
        let update = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !update.isEmpty else { return nil }
        let revised = goal + "\nUpdated instruction: \(update)"
        return revised.count <= DevicePromptPlanner.maximumPromptLength ? revised : nil
    }

    @discardableResult
    func steer(_ instruction: String, target: UUID? = nil) -> Bool {
        guard let id = steeringTarget, target == nil || target == id,
              let index = entries.firstIndex(where: { $0.id == id }),
              let goal = Self.revisedGoal(entries[index].prompt, instruction: instruction),
              visualRunner?.steer(instruction) == true else { return false }
        // The runner resumes on the main actor after this synchronous journal write.
        // Keep the profile, checkpoints, evidence and queue associated with the original request.
        entries[index].prompt = goal
        entries[index].updatedAt = Date()
        return persistOrPause()
    }

    var groupUnavailableReason: String? {
        if isRunning { return "Already running a request." }
        if queuedCount > 0 && !queuePaused && !queueRequiresReview { return "Another request is queued." }
        return agentUnavailableReason
    }

    /// Reserve a ready phone synchronously. The session owns the task just as it
    /// does for a single-phone request, independently of selection or inspector lifetime.
    func submitGroupPrompt(_ prompt: String, persona: PersonaProfile? = nil) -> UUID? {
        guard groupUnavailableReason == nil else { return nil }
        let id = UUID()
        enqueue(id: id, prompt: prompt, workflow: nil, warmUpScript: nil, testAppSwitcher: false, persona: persona, fromGroup: true)
        return isRunning && activeEntry?.id == id ? id : nil
    }

    func submit(testAppSwitcher: Bool = false, workflow: DeviceWorkflow? = nil, details: String = "",
                warmUpScript: WarmUpScript? = nil, persona: PersonaProfile? = nil) {
        let workflow = testAppSwitcher ? nil : workflow
        let warmUpScript = workflow == .warmUp ? warmUpScript : nil
        let prompt = testAppSwitcher ? "Test App Switcher gesture"
            : warmUpScript != nil ? details : workflow?.goal(details: details) ?? draft.trimmingCharacters(in: .whitespacesAndNewlines)
        enqueue(id: UUID(), prompt: prompt, workflow: workflow, details: details,
                warmUpScript: warmUpScript, testAppSwitcher: testAppSwitcher,
                persona: workflow == nil && !testAppSwitcher ? persona : nil)
    }

    private func enqueue(id: UUID, prompt: String, workflow: DeviceWorkflow?, details: String = "", warmUpScript: WarmUpScript?,
                         testAppSwitcher: Bool, persona: PersonaProfile?, fromGroup: Bool = false) {
        guard !retired, !prompt.isEmpty else { return }
        entries.append(DevicePromptEntry(id: id, prompt: prompt, status: .queued,
            message: "Waiting for this phone…", workflow: workflow, scriptTitle: warmUpScript?.title,
            warmUpScript: warmUpScript, testAppSwitcher: testAppSwitcher, persona: persona))
        trimHistory()
        guard journalLoaded else {
            update(id, status: .failed, message: persistenceError ?? "Device history is unavailable.")
            return
        }
        if let workflow, workflow != .clearHomeScreen, details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            update(id, status: .needsInput, message: workflow.summary)
            return
        }
        if let reason = blockedReason() ?? (workflow == nil && !testAppSwitcher ? agentBlockedReason() : nil) {
            update(id, status: .failed, message: reason)
            return
        }
        guard visualRunner != nil, visualBlockedReason() == nil else {
            update(id, status: .failed,
                message: visualBlockedReason() ?? "The selected model needs a live phone screen before it can choose an action.")
            return
        }
        if !fromGroup && !testAppSwitcher && workflow == nil { draft = "" }
        guard persistOrPause() else {
            update(id, status: .failed, message: persistenceError ?? "Unable to save this request.")
            return
        }
        // An explicit, idle-phone request can run alongside a held automation
        // queue. It must never resume, reorder or acknowledge those jobs.
        if !isRunning, !pendingReview, workflow == nil, !testAppSwitcher, queuePaused || queueRequiresReview {
            startNext(restoreDraft: !fromGroup, freshRequest: id)
            return
        }
        if queueRequiresReview, let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].message = "An earlier input is unconfirmed. See Settings → Automation."
            guard persistOrPause() else { return }
        }
        startNext(restoreDraft: !fromGroup)
    }

    func resumeQueue() {
        guard journalLoaded, !queueRequiresReview, persistOrPause() else { return }
        queuePaused = false
        startNext()
    }

    func acknowledgeRestartReview() {
        restartRequiresReview = false
        guard persistOrPause() else { restartRequiresReview = true; return }
        resumeQueue()
    }

    func acknowledgeReview(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.status == .needsReview }) else { return }
        entries[index].reviewedAt = Date()
        entries[index].updatedAt = Date()
        if persistOrPause() { resumeQueue() }
    }

    func cancelQueued(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.status == .queued }) else { return }
        entries[index].status = .cancelled
        entries[index].message = "Removed from the queue before starting."
        entries[index].updatedAt = Date()
        if queuedCount == 0, !pendingReview, persistenceError == nil { queuePaused = false }
        persistOrPause()
    }

    func cancelAllQueued() {
        for id in entries.filter({ $0.status == .queued }).map(\.id) { cancelQueued(id: id) }
    }

    private func startNext(restoreDraft: Bool = true, freshRequest: UUID? = nil) {
        guard !retired, !isRunning, let runner = visualRunner else { return }
        let entry: DevicePromptEntry
        if let freshRequest {
            guard !pendingReview, let fresh = entries.first(where: {
                $0.id == freshRequest && $0.status == .queued && $0.isAgentRequest
            }) else { return }
            entry = fresh
        } else {
            guard !queuePaused, !queueRequiresReview,
                  let next = entries.first(where: { $0.status == .queued }) else { return }
            entry = next
        }
        let id = entry.id
        let prompt = entry.prompt
        let workflow = entry.workflow
        let warmUpScript = entry.warmUpScript
        let testAppSwitcher = entry.testAppSwitcher
        if let reason = blockedReason() ?? visualBlockedReason() ?? (workflow == nil && !testAppSwitcher ? agentBlockedReason() : nil) {
            queuePaused = true
            update(id, status: .queued, message: reason + " Resume the queue when ready.")
            return
        }
        let isInteractive = entry.isAgentRequest
        update(id, status: isInteractive ? .running : .planning,
               message: isInteractive ? "Working…" : "Understanding your request…",
               asyncPersist: isInteractive)
        guard persistenceError == nil else { return }
        isRunning = true
        activeRunID.withLock { $0 = id }
        cancellationMessage = "Stopped. Input already sent to the phone cannot be undone."
        task = Task { [weak self] in
            guard let self else { return }
            var completed = 0
            defer {
                self.activeRunID.withLock { if $0 == id { $0 = nil } }
                self.activeInput = nil
                self.isRunning = false
                self.task = nil
                self.startNext()
            }
            do {
                self.onVisualStart?()
                let progress: @MainActor (String) -> Void = { message in
                    self.update(id, status: .running, message: message, asyncPersist: isInteractive)
                }
                let thoughtLog = self.thoughtLog
                let onThought: @Sendable (PhoneThoughtEntry.Kind, String) -> Void = { kind, text in
                    thoughtLog.record(runID: id, kind: kind, text: text)
                }
                let onActiveInput: @MainActor (PhonePromptAction?) -> Void = { action in
                    self.activeInput = action
                }
                let record: (PhoneVisionStep) -> Void = { recorded in
                    guard !self.retired, let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
                    // The runner retains its own short image history for verification.
                    // Keeping a second copy in every transcript pins full frames per phone.
                    var step = recorded
                    step.beforeFrame = nil
                    step.afterFrame = nil
                    step.playbackStartFrame = nil
                    if let existing = self.entries[index].steps.firstIndex(where: { $0.id == step.id }) {
                        self.entries[index].steps[existing] = step
                    } else {
                        self.entries[index].steps.append(step)
                        completed += 1
                    }
                    self.entries[index].updatedAt = Date()
                    self.persistOrPause()
                }
                let summary = testAppSwitcher
                    ? try await runner.testAppSwitcher(onProgress: progress, onStep: record)
                    : try await runner.run(goal: prompt, workflow: workflow, warmUpScript: warmUpScript, persona: entry.persona,
                        onScriptProgress: { message in
                            guard !self.retired, let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
                            self.entries[index].scriptProgress = message
                            self.persistOrPause()
                        }, onScriptCheckpoint: { checkpoint in
                            guard !self.retired else { throw CancellationError() }
                            guard let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
                            self.entries[index].scriptCheckpoint = checkpoint
                            self.entries[index].updatedAt = Date()
                            try self.persist()
                        }, onSubmissionCheckpoint: { checkpoint in
                            guard !self.retired else { throw CancellationError() }
                            guard let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
                            self.entries[index].submission = checkpoint
                            self.entries[index].updatedAt = Date()
                            try self.persist()
                        }, onTransactionPlan: { plan in
                            guard !self.retired, let index = self.entries.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
                            self.entries[index].transactionPlan = plan
                            try self.persist()
                        }, onTransactionCheckpoint: { checkpoint in
                            guard !self.retired, let index = self.entries.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
                            self.entries[index].transactionCheckpoint = checkpoint
                            self.entries[index].updatedAt = Date()
                            try self.persist()
                        }, onMetrics: { metrics in
                            guard !self.retired, let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
                            self.entries[index].metrics = metrics
                            self.entries[index].updatedAt = Date()
                            self.persistOrPause()
                        }, onThought: onThought, onActiveInput: onActiveInput, onProgress: progress, onStep: record)
                try Task.checkCancellation()
                self.update(id, status: .completed, message: summary)
            } catch is CancellationError {
                self.update(id, status: .cancelled, message: self.cancellationMessage)
            } catch let error as PhonePromptPlanningError {
                guard !Task.isCancelled else {
                    self.update(id, status: .cancelled, message: self.cancellationMessage)
                    return
                }
                self.update(id, status: .needsInput, message: error.localizedDescription)
                if restoreDraft && workflow == nil && self.draft.isEmpty {
                    self.draft = self.entries.first { $0.id == id }?.prompt ?? prompt
                }
            } catch {
                guard !Task.isCancelled else {
                    self.update(id, status: .cancelled, message: self.cancellationMessage)
                    return
                }
                // A watch session that verified the account and then used its whole time ended the way the brief asks. Its last
                // navigation needs no review (Watch never submits content), unless a like or follow tap was still in flight.
                if case PhoneVisionError.sessionTimeUp = error, let script = warmUpScript, script.activity == .watch,
                   let index = self.entries.firstIndex(where: { $0.id == id }), (self.entries[index].scriptCheckpoint?.index ?? 0) > 0,
                   !["like", "follow"].contains(self.entries[index].transactionCheckpoint?.phase ?? "") {
                    if let last = self.entries[index].transactionCheckpoint {
                        self.entries[index].transactionCheckpoint = .init(phase: last.phase, state: last.state, branch: last.branch,
                            status: .completed, input: nil, visits: last.visits)
                    }
                    let viewed = self.entries[index].scriptCheckpoint?.itemsCompleted ?? 0
                    self.update(id, status: .completed, message: "Session time is up after verifying \(viewed) of \(script.itemLimit) item(s).")
                    return
                }
                let prefix = completed > 0 ? "Stopped after \(completed) step\(completed == 1 ? "" : "s"). " : ""
                self.update(id, status: .failed, message: prefix + error.localizedDescription)
                if restoreDraft && workflow == nil && self.draft.isEmpty && completed == 0 {
                    self.draft = self.entries.first { $0.id == id }?.prompt ?? prompt
                }
            }
        }
    }

    func cancel() { cancel(because: "Stopped. Input already sent to the phone cannot be undone.") }

    func cancel(because reason: String) {
        queuePaused = queuedCount > 0
        guard isRunning else { return }
        cancellationMessage = reason
        task?.cancel()
    }

    func retire(because reason: String) {
        guard !retired else { return }
        cancel(because: reason)
        for id in entries.filter({ $0.status.isActive }).map(\.id) {
            update(id, status: .cancelled, message: reason)
        }
        queuePaused = true
        retired = true
        onRetire?()
    }

    private func trimHistory() {
        let terminal = entries.filter { !$0.status.isActive && $0.status != .queued && !($0.status == .needsReview && $0.reviewedAt == nil) }
        let remove = Set(terminal.prefix(max(0, entries.count - 50)).map(\.id))
        entries.removeAll { remove.contains($0.id) }
    }

    private func persist() throws {
        guard !retired else { throw CancellationError() }
        guard journalLoaded else { throw DeviceRunJournal.JournalError.invalidData }
        try journal?.save(entries, restartRequiresReview: restartRequiresReview)
        persistenceError = nil
    }

    @discardableResult private func persistOrPause() -> Bool {
        do { try persist(); return true }
        catch {
            persistenceError = "Could not save device history: " + error.localizedDescription
            queuePaused = true
            cancellationMessage = persistenceError!
            task?.cancel()
            return false
        }
    }

    private func update(_ id: UUID, status: DevicePromptStatus, message: String, asyncPersist: Bool = false) {
        guard !retired, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let unconfirmed = entries[index].submission?.requiresReview == true || entries[index].transactionCheckpoint?.requiresReview == true
        let resolvedStatus: DevicePromptStatus = !status.isActive && status != .queued && unconfirmed ? .needsReview : status
        let resolvedMessage = unconfirmed && !status.isActive
            ? message + " An input may already have taken effect. Check the phone before retrying." : message
        // Avoid redundant @Observable / disk churn when status and message haven't changed.
        if resolvedStatus.isActive && entries[index].status == resolvedStatus && entries[index].message == resolvedMessage {
            return
        }
        entries[index].status = resolvedStatus
        entries[index].message = resolvedMessage
        entries[index].updatedAt = Date()
        if entries.contains(where: { $0.status == .needsReview && $0.reviewedAt == nil }) { queuePaused = true }
        if [.failed, .needsInput, .needsReview, .cancelled].contains(entries[index].status), queuedCount > 0 { queuePaused = true }
        trimHistory()
        if asyncPersist && resolvedStatus.isActive {
            journal?.saveInBackground(entries, restartRequiresReview: restartRequiresReview)
        } else {
            persistOrPause()
        }
    }
}
