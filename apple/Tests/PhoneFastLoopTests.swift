import Foundation

@main @MainActor
enum PhoneFastLoopTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        try await executesMultiActionBatchInSingleTurn()
        try await skipsOCRAndAnimationAbortsInFastDirectMode()
        try await keepsWarmProcessAcrossRunsAndClosesOnError()
        try await keepsChainOfThoughtOffMainThreadUntilSubscribed()
        try await sessionEmitsNoMainThreadStepOrMetricClutterInFastMode()
        try await freshRequestWithHeldAutomation()
        try await invalidReplyRecovery()
        try await screenDescriptionSendsNoInput()
        print("Fast loop tests passed (action batching, zero OCR stall, animation resilience, warm session reuse, off-main-thread thought log, clean session UI)")
    }

    static func freshRequestWithHeldAutomation() async throws {
        let journal = T.journal()
        defer { try? FileManager.default.removeItem(at: journal.fileURL.deletingLastPathComponent()) }
        try journal.save([], restartRequiresReview: true)
        var goals = [String]()
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0) }, decide: { _, _, _ in throw T.Failure.injected },
            perform: { _ in throw T.Failure.injected }, blockedReason: { nil }, fastDirectLoop: true,
            interact: { goal, snapshot, _ in
                goals.append(goal)
                return .init(frameID: snapshot.frame.id,
                             observation: .init(state: .home, appCardsVisible: false, evidence: "Home"),
                             decision: .finished("The Home Screen is visible."), isDirect: true)
            })
        let session = DevicePromptSession(deviceName: "SR2", journal: journal, blockedReason: { nil }, visualRunner: runner)
        session.submit(workflow: .createContent, details: "Held draft")
        session.draft = "close settings"
        session.submit()
        try await T.until { !session.isRunning }
        try T.expect(session.entries.last?.status == .completed && session.queuedCount == 1 &&
                     session.queueRequiresReview && session.restartRequiresReview && goals == ["close settings"],
                     "Agent blocked on an old flag, resumed held automation or cleared its protection")
        try T.expect(session.submitGroupPrompt("Go home") != nil, "Held automation excluded a live phone")
        try await T.until { !session.isRunning }
        let saved = try journal.load()
        try T.expect(saved.map(\.status) == [.queued, .completed, .completed] && goals.count == 2,
                     "A queued task replayed or a stale journal write overwrote the final result")
    }

    static func invalidReplyRecovery() async throws {
        for succeeds in [true, false] {
            var frames = Set<UUID>()
            var inputs = [PhonePromptAction]()
            let runner = PhoneVisualRunner(
                capture: { try T.frame(after: $0, shade: inputs.count) },
                decide: { _, _, _ in throw T.Failure.injected }, perform: { inputs.append($0) },
                blockedReason: { nil }, fastDirectLoop: true,
                interact: { _, snapshot, _ in
                    frames.insert(snapshot.frame.id)
                    if frames.count == 1 || !succeeds {
                        throw PhoneVisionError.invalidDecision("Malformed phone action")
                    }
                    return .init(frameID: snapshot.frame.id,
                        observation: .init(state: .home, appCardsVisible: false, evidence: "Dock"),
                        decision: inputs.isEmpty ? .action(.tap(0.3, 0.9), reason: "Open") : .finished("Opened."), isDirect: true)
                })
            if succeeds {
                _ = try await runner.run(goal: "Open Instagram", onProgress: { _ in }, onStep: { _ in })
                try T.expect(inputs == [.tap(0.3, 0.9)] && frames.count == 3, "Retry didn't use fresh pixels or duplicated input")
            } else {
                try await T.rejects { _ = try await runner.run(goal: "Open Instagram", onProgress: { _ in }, onStep: { _ in }) }
                try T.expect(inputs.isEmpty && frames.count == 2, "Invalid replies caused input or unbounded retries")
            }
        }
    }

    static func screenDescriptionSendsNoInput() async throws {
        var calls = 0
        var inputs = [PhonePromptAction]()
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0) }, decide: { _, _, _ in throw T.Failure.injected },
            perform: { inputs.append($0) }, blockedReason: { nil }, fastDirectLoop: true,
            interact: { _, snapshot, _ in
                calls += 1
                return .init(frameID: snapshot.frame.id,
                    observation: .init(state: .home, appCardsVisible: false, evidence: "Dock"),
                    decision: calls == 1 ? .action(.tap(0.3, 0.9), reason: "Open") : .finished("Instagram is in the Dock."),
                    isDirect: true)
            })
        let result = try await runner.run(goal: "What’s on screen?", onProgress: { _ in }, onStep: { _ in })
        try T.expect(inputs.isEmpty && calls == 2 && result.contains("Instagram"), "Screen description sent phone input")
    }

    static func executesMultiActionBatchInSingleTurn() async throws {
        var dispatched: [PhonePromptAction] = []
        var activeInputs: [PhonePromptAction?] = []
        var modelCalls = 0
        let batch: [PhonePromptAction] = [.tap(0.5, 0.14), .typeText("coffee"), .press(.enter)]
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0, shade: dispatched.count) },
            decide: { _, _, _ in throw T.Failure.injected },
            perform: { dispatched.append($0) },
            blockedReason: { nil },
            fastDirectLoop: true,
            interact: { _, snapshot, history in
                modelCalls += 1
                if modelCalls == 1 {
                    return PhoneInteractionDecision(
                        frameID: snapshot.frame.id,
                        observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Search screen"),
                        decision: .action(batch[0], reason: "Search coffee"),
                        actions: batch,
                        thought: "Tap search, type coffee, and submit",
                        isDirect: true
                    )
                }
                try T.expect(history.count == 3, "Batch actions were not recorded in history")
                return PhoneInteractionDecision(
                    frameID: snapshot.frame.id,
                    observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Results"),
                    decision: .finished("Showing coffee results."),
                    isDirect: true
                )
            }
        )
        let thoughtLog = PhoneThoughtBuffer()
        let runID = UUID()
        let summary = try await runner.run(
            goal: "Search for coffee",
            onThought: { kind, text in thoughtLog.record(runID: runID, kind: kind, text: text) },
            onActiveInput: { activeInputs.append($0) },
            onProgress: { _ in },
            onStep: { _ in }
        )
        try T.expect(summary == "Showing coffee results." && modelCalls == 2 && dispatched == batch,
            "Multi-action batch did not complete in 2 turns")
        try T.expect(activeInputs.last == .some(nil) && activeInputs.compactMap({ $0 }) == batch,
            "Active input marker did not track batched actions and clear at finish")
        let thoughts = thoughtLog.entries(for: runID)
        try T.expect(thoughts.contains { $0.kind == .reasoning && $0.text == "Tap search, type coffee, and submit" }
            && thoughts.filter { $0.kind == .action }.count == 3
            && thoughts.contains { $0.kind == .timing },
            "Off-main-thread thought log missed reasoning, actions, or timing")
    }

    static func skipsOCRAndAnimationAbortsInFastDirectMode() async throws {
        var introspectCalls = 0
        var watchInstalled = 0
        var isCurrentCalls = 0
        var modelCalls = 0
        let route = PhoneControlRoute(deviceID: "D1", physicalID: "P1", sourceID: "S1", stream: UUID(), connection: UUID())
        let control = PhoneVisualRunner.Control(
            route: { route },
            watch: { _, _ in watchInstalled += 1 },
            targetIsCurrent: { _, _ in false } // Would abort legacy loop
        )
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0, source: "S1", shade: modelCalls) },
            decide: { _, _, _ in throw T.Failure.injected },
            perform: { _ in },
            blockedReason: { nil },
            control: control,
            fastDirectLoop: true,
            introspect: { frame in
                introspectCalls += 1
                return PhoneAppSnapshot(frame: frame)
            },
            isCurrent: { _ in
                isCurrentCalls += 1
                return false
            },
            interact: { _, snapshot, _ in
                modelCalls += 1
                if modelCalls == 1 {
                    return PhoneInteractionDecision(
                        frameID: snapshot.frame.id,
                        observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Video"),
                        decision: .action(.tap(0.5, 0.5), reason: "Tap"),
                        actions: [.tap(0.5, 0.5)],
                        isDirect: true
                    )
                }
                return PhoneInteractionDecision(
                    frameID: snapshot.frame.id,
                    observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Done"),
                    decision: .finished("Done."),
                    isDirect: true
                )
            }
        )
        let result = try await runner.run(goal: "Tap the video", onProgress: { _ in }, onStep: { _ in })
        try T.expect(result == "Done." && introspectCalls == 0 && watchInstalled == 0 && isCurrentCalls == 0,
            "Fast direct loop ran OCR or animation vetoes unnecessarily")
    }

    static func keepsWarmProcessAcrossRunsAndClosesOnError() async throws {
        var finished = 0
        var ended = 0
        var shouldFail = false
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0) },
            decide: { _, _, _ in throw T.Failure.injected },
            perform: { _ in },
            blockedReason: { nil },
            finishInteraction: { finished += 1 },
            endInteraction: { ended += 1 },
            fastDirectLoop: true,
            interact: { _, snapshot, _ in
                if shouldFail { throw PhoneVisionError.unavailable("Injected failure") }
                return PhoneInteractionDecision(
                    frameID: snapshot.frame.id,
                    observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Done"),
                    decision: .finished("Completed."),
                    isDirect: true
                )
            }
        )
        _ = try await runner.run(goal: "First task", onProgress: { _ in }, onStep: { _ in })
        try T.expect(finished == 1 && ended == 0, "Clean completion closed the warm session instead of resetting thread")
        shouldFail = true
        try await T.rejects { _ = try await runner.run(goal: "Second task", onProgress: { _ in }, onStep: { _ in }) }
        try T.expect(finished == 1 && ended == 1, "Failed run did not tear down the planner session")
    }

    static func keepsChainOfThoughtOffMainThreadUntilSubscribed() async throws {
        let buffer = PhoneThoughtBuffer(maxEntriesPerRun: 10, maxRuns: 5)
        let runID = UUID()
        // Record from background threads without any subscriber attached.
        await Task.detached(priority: .utility) {
            buffer.appendReasoningDelta("First ", for: runID)
            buffer.appendReasoningDelta("thought", for: runID)
            buffer.finishReasoningBlock(for: runID)
            buffer.record(runID: runID, kind: .action, text: "Tap at 50%, 50%")
        }.value
        let initial = buffer.entries(for: runID)
        try T.expect(initial.count == 2 && initial[0].kind == .reasoning && initial[0].text == "First thought"
            && initial[1].kind == .action && initial[1].text == "Tap at 50%, 50%",
            "Off-main-thread buffer did not coalesce reasoning deltas or store action")

        // Subscribe on demand (simulating toggling Show Chain of Thought ON).
        let stream = buffer.updates(for: runID)
        let received = Task {
            var count = 0
            for await _ in stream {
                count += 1
                if count >= 1 { break }
            }
            return count
        }
        await Task.yield()
        await Task.detached(priority: .utility) {
            buffer.record(runID: runID, kind: .timing, text: "0.42s total")
        }.value
        let wakeups = await received.value
        try T.expect(wakeups == 1, "Subscribed Chain of Thought observer did not receive update")
    }

    static func sessionEmitsNoMainThreadStepOrMetricClutterInFastMode() async throws {
        let thoughtLog = PhoneThoughtBuffer()
        let runner = PhoneVisualRunner(
            capture: { try T.frame(after: $0) },
            decide: { _, _, _ in throw T.Failure.injected },
            perform: { _ in },
            blockedReason: { nil },
            fastDirectLoop: true,
            interact: { _, snapshot, history in
                if history.isEmpty {
                    return PhoneInteractionDecision(
                        frameID: snapshot.frame.id,
                        observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Screen"),
                        decision: .action(.tap(0.3, 0.4), reason: "Tap"),
                        actions: [.tap(0.3, 0.4)],
                        thought: "Opening target",
                        isDirect: true
                    )
                }
                return PhoneInteractionDecision(
                    frameID: snapshot.frame.id,
                    observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Done"),
                    decision: .finished("Opened."),
                    isDirect: true
                )
            }
        )
        let session = DevicePromptSession(deviceName: "Phone", thoughtLog: thoughtLog, blockedReason: { nil }, visualRunner: runner)
        session.draft = "Open target"
        session.submit()
        try await T.until { !session.isRunning }
        let entry = session.entries.last!
        try T.expect(entry.status == .completed && entry.message == "Opened.", "Fast run did not complete cleanly")
        try T.expect(entry.steps.isEmpty && entry.metrics == nil && entry.transactionPlan == nil && entry.transactionCheckpoint == nil,
            "Fast direct run leaked intermediary steps, metrics, or transaction metadata onto @MainActor entry")
        let recorded = thoughtLog.entries(for: entry.id)
        try T.expect(recorded.contains { $0.kind == .reasoning && $0.text == "Opening target" }
            && recorded.contains { $0.kind == .action }
            && recorded.contains { $0.kind == .timing },
            "Session did not capture chain of thought off-main-thread")
    }
}
