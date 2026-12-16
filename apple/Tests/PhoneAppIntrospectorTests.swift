import Foundation
import CoreText
import ImageIO

@main @MainActor enum PhoneAppIntrospectorTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        try await observeActVerifyAcrossApps()
        try await framePacingAndMetrics()
        try await uncertainActionsAreNeverReplayed()
        try await failuresAndCaptureIntegrity()
        try await changedDuringPlanning()
        try await cancellationAndIntrospectionFallback()
        try await durableProgress()
        try await responseContract()
        try await accessibilityEvidence()
        try await independentReaders()
        try await partialIntrospection()
        print("App introspection tests passed (adaptive loop, cross-app evidence, verification, budgets, capture integrity, cancellation, fallback, journal, schema, accessibility)")
    }

    @MainActor final class Rig {
        var captures = 0
        var calls = 0
        var actions: [PhonePromptAction] = []
        var history: [PhoneVisionStep] = []
        var trace: [String] = []
        var checkpoints: [PhoneTransactionCheckpoint] = []
        var metrics: PhoneRunMetrics?
        var plan: PhoneTransactionPlan?
        var blocked: String?
        var limit = 4
        var duration = 15.0
        var capture: ((Date) async throws -> PhoneScreenFrame)?
        var introspect: ((PhoneScreenFrame) async throws -> PhoneAppSnapshot)?
        var isCurrent: ((PhoneAppSnapshot) async throws -> Bool)?
        var decide: ((PhoneAppSnapshot, [PhoneVisionStep]) async throws -> PhoneInteractionDecision)?

        func runner() -> PhoneVisualRunner {
            PhoneVisualRunner(capture: { after in
                self.captures += 1; self.trace.append("capture")
                return try await self.capture?(after) ?? T.frame(after: after)
            }, decide: { _, _, _ in throw T.Failure.assertion("Called coordinate-only locator") }, perform: {
                self.trace.append("perform"); self.actions.append($0)
            }, blockedReason: { self.blocked }, maximumSteps: limit, maximumDuration: duration,
            compile: { _, _, _ in throw T.Failure.assertion("Compiled general request before observing") },
            introspect: introspect, isCurrent: isCurrent, interact: { _, snapshot, history in
                self.calls += 1; self.history = history; self.trace.append("model")
                if let decide = self.decide { return try await decide(snapshot, history) }
                return Self.result(snapshot, history.isEmpty ? .action(.tap(0.3, 0.4), reason: "Open the visible control") : .finished("Result visible"),
                                   effect: history.isEmpty ? .none : .succeeded)
            })
        }

        static func result(_ snapshot: PhoneAppSnapshot, _ decision: PhoneVisionDecision,
                           effect: PhoneInteractionDecision.Effect = .none, frameID: UUID? = nil) -> PhoneInteractionDecision {
            let expected: String
            if case .action = decision { expected = "The requested screen is visible" } else { expected = "" }
            return .init(frameID: frameID ?? snapshot.frame.id,
                observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Visible app controls"),
                decision: decision, previousEffect: effect, effectEvidence: "Observed the current controls", expectedChange: expected)
        }

        func run(checkpoint: ((PhoneTransactionCheckpoint) throws -> Void)? = nil) async throws -> String {
            try await runner().run(goal: "Find the document in Files, open it, and read the title", onTransactionPlan: {
                try $0.validate(); self.plan = $0; self.trace.append("savePlan")
            }, onTransactionCheckpoint: {
                self.checkpoints.append($0); self.trace.append($0.status.rawValue); try checkpoint?($0)
            }, onMetrics: { self.metrics = $0 }, onProgress: { _ in }, onStep: { _ in })
        }
    }

    static func observeActVerifyAcrossApps() async throws {
        let rig = Rig()
        var frames: [UUID] = []
        rig.introspect = { frame in
            frames.append(frame.id)
            return .init(frame: frame, accessibility: .init(bundleID: frames.count == 1 ? "com.example.files" : "com.example.reader", tree: "Button Open"))
        }
        rig.decide = { snapshot, history in
            try T.expect(snapshot.frame.id == frames.last, "Inspection and image were not bound together")
            if history.isEmpty {
                try T.expect(snapshot.accessibility?.bundleID == "com.example.files", "Wrong initial app evidence")
                return Rig.result(snapshot, .action(.tap(0.2, 0.3), reason: "Open document"))
            }
            try T.expect(snapshot.accessibility?.bundleID == "com.example.reader", "App context was cached after switching")
            try T.expect(history.last?.afterFrame?.id == snapshot.frame.id, "Verification lacks current frame")
            try T.expect(history.last?.expectedChange != nil, "Previous effect was not passed to the planner")
            if history.count == 1 { return Rig.result(snapshot, .action(.swipe(.up), reason: "Read next page"), effect: .succeeded) }
            return Rig.result(snapshot, .finished("Title visible"), effect: .succeeded)
        }
        _ = try await rig.run()
        try T.expect(rig.actions == [.tap(0.2, 0.3), .swipe(.up)] && rig.captures == 3 && rig.calls == 3,
                     "Loop must use one model call per capture, verifying before advancing")
        try T.expect(rig.metrics?.visionCalls == 3 && rig.metrics?.classificationCalls == 0, "Duplicated vision work")
        try T.expect(rig.trace.firstIndex(of: "savePlan")! < rig.trace.firstIndex(of: "perform")!, "No saved recovery state")
        try T.expect(rig.checkpoints.filter { $0.status == .dispatching }.count == 2 && rig.checkpoints.last?.status == .completed,
                     "Actions were not journaled or completed")
        let last = Rig(); last.limit = 1
        _ = try await last.run()
        try T.expect(last.captures == 2 && last.actions.count == 1, "Final allowed action was not verified")
    }

    static func framePacingAndMetrics() async throws {
        let initial = try T.frame(after: Date(), shade: 0)
        let final = try T.frame(after: Date(), shade: 2)
        var pacing = PhoneFramePacing(before: initial.cgImage)
        try T.expect(!pacing.ready(initial.cgImage, elapsed: 0), "Pre-dispatch sample counted")
        try T.expect(!pacing.ready(final.cgImage, elapsed: 0.03), "Single frame accepted mid-animation")
        try T.expect(pacing.ready(final.cgImage, elapsed: 0.08), "Stable update waited for the fixed delay")
        pacing = PhoneFramePacing(before: initial.cgImage)
        try T.expect(!pacing.ready(initial.cgImage, elapsed: 0.04) &&
            !pacing.ready(initial.cgImage, elapsed: 0.09) &&
            pacing.ready(initial.cgImage, elapsed: 0.14), "Delayed feedback lost its grace period")
        pacing = PhoneFramePacing(before: initial.cgImage)
        for i in 1...4 {
            let image = i.isMultiple(of: 2) ? initial.cgImage : final.cgImage
            try T.expect(pacing.ready(image, elapsed: Double(i) * 0.05) == (i == 4), "Animation pacing unbounded or premature")
        }

        var trace: [String] = []
        var last: UUID?
        var dispatched: Date?
        var metrics: PhoneRunMetrics?
        let runner = PhoneVisualRunner(capture: { barrier in
            trace.append("first")
            let frame = try T.frame(after: barrier)
            last = frame.id
            return frame
        }, decide: { _, _, _ in throw T.Failure.injected }, perform: { _ in throw T.Failure.injected },
        blockedReason: { nil }, interactiveInput: .init(perform: { _ in
            trace.append("dispatch")
            dispatched = Date()
        }, captureAfterInput: { after, before in
            trace.append("settle")
            try T.expect(after >= dispatched! && before.id == last, "Incorrect input fence")
            return try T.frame(after: after, shade: 1)
        }), prepareInteraction: { _, _ in trace.append("prepare") },
        endInteraction: { trace.append("close") },
        introspect: { trace.append("inspect"); return .init(frame: $0) },
        interact: { _, snapshot, history in
            trace.append("plan")
            if history.isEmpty { return Rig.result(snapshot, .action(.tap(0.3, 0.4), reason: "Open")) }
            return Rig.result(snapshot, .finished("Open"), effect: .succeeded)
        })
        _ = try await runner.run(goal: "Open the document", onMetrics: { metrics = $0 },
            onProgress: { _ in }, onStep: { _ in })
        try T.expect(trace == ["first", "prepare", "inspect", "plan", "dispatch", "settle",
            "prepare", "inspect", "plan", "close"], "Interactive dispatch, preparation or verification out of order")
        try T.expect(metrics?.firstInputSeconds != nil && metrics?.firstVerifiedInputSeconds != nil &&
            metrics!.firstInputSeconds! <= metrics!.firstVerifiedInputSeconds!, "Missing timing data")
    }

    static func uncertainActionsAreNeverReplayed() async throws {
        for proposed: PhoneVisionDecision in [.action(.tap(0.3, 0.4), reason: "Retry"), .finished("Done"), .wait(seconds: 0.25, reason: "Loading")] {
            let rig = Rig()
            rig.decide = { snapshot, history in
                Rig.result(snapshot, history.isEmpty ? .action(.typeText("hello"), reason: "Enter text") : proposed,
                           effect: history.isEmpty ? .none : .uncertain)
            }
            try await T.rejects { _ = try await rig.run() }
            try T.expect(rig.actions == [.typeText("hello")] && rig.calls <= 4, "Uncertain input repeated or waited without a bound")
            try T.expect(rig.checkpoints.last?.requiresReview == true, "Uncertain input lost its review checkpoint")
        }
        let failed = Rig()
        failed.decide = { snapshot, history in
            Rig.result(snapshot, .action(.typeText("hello"), reason: "Enter text"), effect: history.isEmpty ? .none : .failed)
        }
        try await T.rejects { _ = try await failed.run() }
        try T.expect(failed.actions.count == 1, "Failed typing was blindly replayed")
    }

    static func failuresAndCaptureIntegrity() async throws {
        for kind in ["stale", "source", "duplicate", "bad-image", "wrong-decision", "wrong-inspection"] {
            let rig = Rig(); let id = UUID()
            rig.capture = { after in
                try T.frame(after: after, id: kind == "duplicate" ? id : UUID(),
                    source: kind == "source" && rig.captures > 1 ? "Other phone" : "Phone",
                    stale: kind == "stale", malformed: kind == "bad-image")
            }
            if kind == "wrong-decision" {
                rig.decide = { snapshot, _ in Rig.result(snapshot, .action(.tap(0.3, 0.4), reason: "Wrong frame"), frameID: UUID()) }
            }
            if kind == "wrong-inspection" {
                rig.introspect = { _ in .init(frame: try T.frame(after: Date())) }
            }
            try await T.rejects { _ = try await rig.run() }
            try T.expect(rig.actions.count == (["source", "duplicate"].contains(kind) ? 1 : 0), "Invalid \(kind) authorized input")
        }
        let journal = Rig()
        try await T.rejects { _ = try await journal.run { if $0.status == .dispatching { throw CocoaError(.fileWriteUnknown) } } }
        try T.expect(journal.actions.isEmpty, "Journal failure dispatched an input")
        let unavailable = Rig()
        unavailable.decide = { snapshot, _ in
            unavailable.blocked = "Disconnected"
            return Rig.result(snapshot, .action(.tap(0.2, 0.3), reason: "Tap"))
        }
        try await T.rejects { _ = try await unavailable.run() }
        try T.expect(unavailable.actions.isEmpty, "Disconnection after inference ignored")
    }

    static func changedDuringPlanning() async throws {
        let frame = try T.frame(after: Date())
        let changed = try T.frame(after: frame.capturedAt, shade: 3)
        try T.expect(try PhoneVisualRunner.screenStillMatches(frame, sourceID: frame.sourceID, image: frame.cgImage,
            capturedAt: frame.capturedAt), "A current preview was rejected")
        try T.expect(try !PhoneVisualRunner.screenStillMatches(frame, sourceID: frame.sourceID, image: changed.cgImage,
            capturedAt: changed.capturedAt), "A replaced screen authorized an old target")
        try await T.rejects {
            _ = try PhoneVisualRunner.screenStillMatches(frame, sourceID: "other", image: frame.cgImage, capturedAt: frame.capturedAt)
        }
        try await T.rejects {
            _ = try PhoneVisualRunner.screenStillMatches(frame, sourceID: frame.sourceID, image: frame.cgImage,
                capturedAt: frame.capturedAt, now: frame.capturedAt.addingTimeInterval(5))
        }
        let rig = Rig()
        var checks = 0
        rig.isCurrent = { _ in checks += 1; return checks == 2 || checks == 4 }
        rig.decide = { snapshot, history in
            if history.isEmpty {
                return Rig.result(snapshot, .action(.tap(checks == 0 ? 0.1 : 0.8, 0.5), reason: "Open"))
            }
            return Rig.result(snapshot, .finished("Visible"), effect: .succeeded)
        }
        _ = try await rig.run()
        try T.expect(checks == 4 && rig.actions == [.tap(0.8, 0.5)] &&
                     rig.checkpoints.filter { $0.status == .dispatching }.count == 1,
                     "Stale action or completion accepted, or a pending input replayed")
        let unstable = Rig()
        unstable.isCurrent = { _ in false }
        try await T.rejects { _ = try await unstable.run() }
        try T.expect(unstable.actions.isEmpty && unstable.calls == 3, "Changing screens must have bounded retries")
    }

    static func cancellationAndIntrospectionFallback() async throws {
        let fallback = Rig()
        fallback.introspect = { _ in throw CocoaError(.fileReadUnknown) }
        _ = try await fallback.run()
        try T.expect(fallback.actions.count == 1, "Optional introspection failure prevented screenshot operation")
        let timeout = Rig(); let inspection = T.Gate()
        timeout.introspect = { frame in await inspection.wait(); return .init(frame: frame) }
        timeout.decide = { snapshot, _ in Rig.result(snapshot, .finished("Already visible")) }
        _ = try await timeout.run()
        inspection.release()
        try T.expect(timeout.calls == 1 && timeout.actions.isEmpty, "Slow introspection blocked the model")
        for cancel in [false, true] {
            let rig = Rig(); let gate = T.Gate()
            if !cancel { rig.duration = 0.05 }
            rig.decide = { snapshot, _ in
                await gate.wait()
                return Rig.result(snapshot, .action(.tap(0.3, 0.4), reason: "Late action"))
            }
            let task = Task { try await rig.run() }
            try await T.until { gate.waiting }
            if cancel { task.cancel() }
            try await T.rejects { _ = try await task.value }
            gate.release(); await Task.yield()
            try T.expect(rig.actions.isEmpty, "Late model result dispatched after cancellation/deadline")
        }
    }

    static func durableProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rig = Rig()
        let journal = DeviceRunJournal(deviceIdentifier: "phone", directory: directory)
        let session = DevicePromptSession(deviceName: "Phone", deviceIdentifier: "phone", journal: journal, blockedReason: { nil },
            visualRunner: rig.runner(), visualBlockedReason: { nil })
        session.draft = "Open the current document"
        session.submit()
        try await T.until { !session.isRunning }
        let saved = try journal.load().last!
        try T.expect(saved.status == .completed && saved.steps.count == 1, "Before/after update duplicated the action in history")
        try T.expect(saved.steps[0].expectedChange != nil && saved.steps[0].observedEffect?.hasPrefix("succeeded:") == true,
                     "Journal lost expected or observed effects")
        try T.expect(saved.transactionCheckpoint?.status == .completed, "Restored interactive checkpoint is invalid")
    }

    static func responseContract() async throws {
        let frame = try T.frame(after: Date())
        func response(kind: String = "tap", expected: String = "Document opens") throws -> Data {
            let action: [String: Any] = kind == "tap" ? ["kind": kind, "x": 0.2, "y": 0.3, "reason": "Open"] : ["kind": kind, "reason": "Home"]
            return try JSONSerialization.data(withJSONObject: [
                "screen": ["state": "foregroundApp", "appCardsVisible": false, "evidence": "Document icon"],
                "decision": action, "previousEffect": "none", "effectEvidence": "No previous input", "expectedChange": expected
            ])
        }
        let parsed = try PhoneInteractionDecision.decode(response(), goal: "Open document", frame: frame)
        let description = try PhoneInteractionDecision.decode(response(kind: "finished", expected: ""),
            goal: "What's on screen?", frame: frame)
        try T.expect(description.decision == .finished("Document icon"), "Description omitted the actual screen evidence")
        let wrongFrame = try JSONSerialization.data(withJSONObject: [
            "kind": "done", "message": "Ready", "frameID": UUID().uuidString])
        try await T.rejects { _ = try PhoneInteractionDecision.decode(wrongFrame, goal: "Read", frame: frame) }
        try T.expect(parsed.frameID == frame.id && parsed.decision == .action(.tap(0.2, 0.3), reason: "Open"), "Decision detached from capture")
        try await T.rejects { _ = try PhoneInteractionDecision.decode(response(expected: ""), goal: "Open", frame: frame) }
        try await T.rejects { _ = try PhoneInteractionDecision.decode(response(kind: "home"), goal: "Go Home", frame: frame) }
        let direct = try PhoneInteractionDecision.decode(response(kind: "home"), goal: "Go Home", frame: frame, allowHome: true)
        try T.expect(direct.decision == .action(.home, reason: "Home"), "Runner Home capability ignored")
        let schema = try JSONSerialization.jsonObject(with: PhoneInteractionDecision.schema()) as! [String: Any]
        let required = schema["required"] as! [String]
        try T.expect(Set(required) == ["actions", "kind", "message", "seconds", "socialAction", "surface", "thought", "video"],
            "Direct replies must identify the current iPhone surface")
        try T.expect(!required.contains("previousEffect") && !required.contains("screen"),
            "Interactive schema must not require verbose per-turn verification metadata")
        for (surface, state) in [("settings", PhoneScreenObservation.State.foregroundApp),
                                 ("home", .home), ("assistiveTouch", .assistiveTouch),
                                 ("appSwitcher", .appSwitcher), ("spotlight", .spotlight), ("dialog", .dialog)] {
            let data = try JSONSerialization.data(withJSONObject: ["kind": "done", "surface": surface])
            let answer = try PhoneInteractionDecision.decode(data, goal: "Go Home", frame: frame)
            try T.expect(answer.observation.state == state && answer.observation.appCardsVisible == (state == .appSwitcher)
                         && answer.foregroundAppName == (surface == "settings" ? "Settings" : nil), "Wrong iOS surface")
        }
        let bogus = try JSONSerialization.data(withJSONObject: ["kind": "done", "surface": "desktop"])
        try await T.rejects { _ = try PhoneInteractionDecision.decode(bogus, goal: "Go Home", frame: frame) }

        // Verify direct multi-action batch decoding and validation.
        let batchData = try JSONSerialization.data(withJSONObject: [
            "kind": "act",
            "actions": [
                ["kind": "tap", "x": 0.5, "y": 0.12],
                ["kind": "typeText", "text": "coffee"],
                ["kind": "press", "key": "enter"]
            ],
            "message": NSNull(),
            "seconds": NSNull(),
            "thought": "Search for coffee"
        ] as [String: Any])
        let batch = try PhoneInteractionDecision.decode(batchData, goal: "Search coffee", frame: frame)
        try T.expect(batch.isDirect && batch.actions == [.tap(0.5, 0.12), .typeText("coffee"), .press(.enter)]
            && batch.thought == "Search for coffee", "Direct multi-action batch failed to decode")
        let tooMany = try JSONSerialization.data(withJSONObject: [
            "kind": "act",
            "actions": Array(repeating: ["kind": "tap", "x": 0.5, "y": 0.5] as [String: Any], count: 7),
            "message": NSNull(), "seconds": NSNull(), "thought": NSNull()
        ] as [String: Any])
        try await T.rejects { _ = try PhoneInteractionDecision.decode(tooMany, goal: "Tap", frame: frame) }
        let directHome = try JSONSerialization.data(withJSONObject: [
            "kind": "act", "actions": [["kind": "home"]], "message": NSNull(), "seconds": NSNull(), "thought": NSNull()
        ] as [String: Any])
        try await T.rejects { _ = try PhoneInteractionDecision.decode(directHome, goal: "Go Home", frame: frame, allowHome: false) }
        let allowedHome = try PhoneInteractionDecision.decode(directHome, goal: "Go Home", frame: frame, allowHome: true)
        try T.expect(allowedHome.actions == [.home], "Runner Home capability ignored in direct batch")

        let prompt = PhoneInteractionDecision.prompt(goal: "Search the exact phrase", snapshot: .init(frame: frame), history: [])
        try T.expect(prompt.contains(frame.id.uuidString) && prompt.contains("Goal: Search the exact phrase"),
            "Prompt lacks capture identity or goal")
        let warmPrompt = PhoneInteractionDecision.prompt(goal: "Search the exact phrase", snapshot: .init(frame: frame),
            history: [.init(id: UUID(), number: 1, action: "Tap", detail: "", capturedAt: frame.capturedAt, input: .tap(0.5, 0.2))],
            warmTurn: true, recentActionCount: 1)
        try T.expect(warmPrompt.contains("Confirmed commands:") && warmPrompt.contains(frame.id.uuidString) && !warmPrompt.contains("Goal:"),
            "Warm turn prompt should stay compact without repeating full goal")
        try T.expect(!PhoneInteractionDecision.instructions.contains("1–2 words"), "Generic introspector inherited social-app search constraints")
    }

    static func accessibilityEvidence() async throws {
        let absent = await PhoneAppIntrospector.accessibility(client: nil)
        try T.expect(absent == nil, "Missing runner must be optional")
        let stable = await PhoneAppIntrospector.accessibility(client: EvidenceRunner(switchApp: false))
        try T.expect(stable?.bundleID == "com.example.app" && stable?.tree.count == 8_000, "Accessibility evidence was not bounded")
        let changed = await PhoneAppIntrospector.accessibility(client: EvidenceRunner(switchApp: true))
        try T.expect(changed == nil, "Mixed-app accessibility evidence was accepted")
    }

    static func independentReaders() async throws {
        let gate = T.Gate()
        var starts = 0
        let slow = PhoneAppIntrospector.TextReader { frame in
            starts += 1
            await gate.wait()
            return [.init(text: frame.sourceID, confidence: 1, bounds: .zero)]
        }
        let fast = PhoneAppIntrospector.TextReader { frame in
            [.init(text: frame.sourceID, confidence: 1, bounds: .zero)]
        }
        let a = try T.frame(after: Date(), source: "A")
        let b = try T.frame(after: Date(), source: "B")
        let first = Task { try await PhoneAppIntrospector.inspect(a, reader: slow) }
        try await T.until { gate.waiting }
        let other = try await PhoneAppIntrospector.inspect(b, reader: fast)
        try T.expect(other.text.map(\.text) == ["B"], "Another phone's OCR was blocked")
        let late = try await first.value
        let next = try await PhoneAppIntrospector.inspect(T.frame(after: Date(), source: "A"), reader: slow)
        gate.release()
        try T.expect(starts == 1 && next.text.isEmpty && late.text.isEmpty, "OCR piled up or leaked across captures")
        let started = ContinuousClock.now
        let partial = try await PhoneAppIntrospector.inspect(b, client: EvidenceRunner(switchApp: false, slow: true), reader: fast)
        try T.expect(ContinuousClock.now - started < .milliseconds(800), "Optional evidence exceeded its budget")
        try T.expect(partial.text.map(\.text) == ["B"] && partial.accessibility == nil, "Slow tree discarded completed OCR")
    }

    static func partialIntrospection() async throws {
        let context = CGContext(data: nil, width: 600, height: 800, bitsPerComponent: 8, bytesPerRow: 2400,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
        let label = NSAttributedString(string: "Save document", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 36, nil)
        ])
        context.textPosition = CGPoint(x: 40, y: 700)
        CTLineDraw(CTLineCreateWithAttributedString(label), context)
        let image = context.makeImage()!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        try T.expect(CGImageDestinationFinalize(destination), "Could not render OCR fixture")
        let frame = PhoneScreenFrame(id: UUID(), capturedAt: Date(), pixelWidth: 600, pixelHeight: 800,
            jpegData: data as Data, cgImage: image, sourceID: "Phone")
        // Load Vision before measuring the collection budget; cold model loading is allowed
        // to time out and fall back to the image on the first real observation.
        let recognized = await PhoneAppIntrospector.TextReader().read(frame)
        try T.expect(recognized.contains { $0.text.contains("Save document") }, "OCR fixture text was not recognized")
        let started = ContinuousClock.now
        let snapshot = try await PhoneAppIntrospector.inspect(frame, client: EvidenceRunner(switchApp: false, slow: true))
        try T.expect(ContinuousClock.now - started < .seconds(2), "Slow accessibility request blocked OCR")
        try T.expect(snapshot.accessibility == nil && snapshot.frame.id == frame.id, "Timed-out tree leaked into the capture")
        let text = snapshot.text.first { $0.text.contains("Save document") }
        try T.expect(text != nil && text!.y < 0.2 && text!.x < 0.1,
                     "Completed OCR was lost, or its coordinates use the wrong origin: \(snapshot.text)")
    }

    actor EvidenceRunner: PhoneRunnerServing {
        let switchApp: Bool
        let slow: Bool
        var reads = 0
        init(switchApp: Bool, slow: Bool = false) { self.switchApp = switchApp; self.slow = slow }
        func appState(target: RunnerTarget) async throws -> AppStateResponse {
            if slow { try await Task.sleep(for: .seconds(10)) }
            reads += 1
            return .init(bundleID: switchApp && reads > 1 ? "com.example.app.editor" : "com.example.app", state: .foreground, springboardForeground: false)
        }
        func tree(target: RunnerTarget, maxDepth: Int?) async throws -> TreeResponse { .init(target: target, tree: String(repeating: "a", count: 20_000)) }
        func health() async throws -> HealthResponse { throw T.Failure.assertion("Unexpected runner input") }
        func tap(_ request: TapRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func drag(_ request: DragRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func swipe(_ request: SwipeRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func pinch(_ request: PinchRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func type(_ request: TypeRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func pressKey(_ request: KeyRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func pressButton(_ request: PressButtonRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func openApp(_ request: OpenAppRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func performAlertAction(_ request: AlertActionRequest) async throws { throw T.Failure.assertion("Unexpected runner input") }
        func alerts(target: RunnerTarget) async throws -> AlertsResponse { throw T.Failure.assertion("Unexpected runner input") }
        func locked() async throws -> LockedResponse { throw T.Failure.assertion("Unexpected runner input") }
        func screenshot() async throws -> Data { throw T.Failure.assertion("Unexpected runner input") }
    }
}
