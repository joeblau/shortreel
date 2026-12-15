import Foundation

@main @MainActor enum PhoneSemanticDecisionTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        try responseValidation()
        try frameAndQuestionIsolation()
        try await evaluatorUsesScreenshot()
        try await batchedRunner()
        try await nextStateReusesVerifiedFrame()
        try await abstentionOverridesShortcut()
        try groundingValidation()
        try await groundedPipeline()
        try await failedVerificationDoesNotExecuteProposal()
        try observationScheduling()
        try await localPlaybackSampling()
        try await instagramNestedAccountNavigation()
        try await verifiedHomeNavigation(menuOpens: true)
        try await verifiedHomeNavigation(menuOpens: false)
        try await verifiedHomeNavigation(menuOpens: true, switcher: true)
        try await instagramDropdownAccount(selected: "row0")
        try await instagramDropdownAccount(selected: "row1")
        try textReadbackSchema()
        try await textVerification(readback: "mobile trading", selected: "confirmed", succeeds: true)
        try await textVerification(readback: "mobile", selected: "confirmed", succeeds: false)
        try await textVerification(readback: nil, selected: "confirmed", succeeds: false)
        try await textVerification(readback: "mobile trading", selected: nil, succeeds: false)
        try await textVerification(readback: "mobile", selected: "confirmed", succeeds: false, fieldOCR: true)
        try await textVerification(readback: "mobile trading", selected: nil, succeeds: false, fieldOCR: true)
        try await smallScreenChangeVerification()
        try await repairSearchText(succeeds: true)
        try await repairSearchText(succeeds: false)
        try await repairSearchText(succeeds: true, alreadyEntered: true)
        try await repairSearchText(succeeds: false, repairAbstains: true)
        print("LLM SemanticIf tests passed: schema validation, abstention, frame isolation, screenshot fallback, and batched execution")
    }

    static var question: PhoneTransactionQuestion {
        .init(id: "launch.current", evidence: "Current screenshot", options: [
            .init(id: "ready", description: "The requested app is visible without a blocking dialog."),
            .init(id: "blocked", description: "A dialog blocks the app.")])
    }

    static func response(answers: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "screen": ["state": "foregroundApp", "appCardsVisible": false, "evidence": "The app is visible."],
            "answers": answers
        ])
    }

    static func responseValidation() throws {
        let frame = UUID()
        let data = try response(answers: [question.id: ["selected": "ready", "evidence": "The app fills the screen."]])
        let observation = try PhonePlannerResponse.observation(from: data, questions: [question], frameID: frame)
        try T.expect(observation.semanticDecisions?.first?.answer.selected == "ready", "Valid branch was lost")
        let uncertain = try response(answers: [question.id: ["selected": NSNull(), "evidence": "The screen is unreadable."]])
        let parsed = try PhonePlannerResponse.observation(from: uncertain, questions: [question], frameID: frame)
        try T.expect(parsed.semanticDecisions?.count == 1 && parsed.semanticDecisions?.first?.answer.selected == nil,
                     "Abstention was lost or turned into a guessed branch")
        let invalid: [[String: Any]] = [[:], ["other": ["selected": "ready", "evidence": "visible"]],
            [question.id: ["selected": "invented", "evidence": "visible"]],
            [question.id: ["selected": "ready", "evidence": ""]],
            [question.id: ["selected": "ready", "evidence": "visible", "confidence": 0.99]],
            [question.id: ["selected": true, "evidence": "visible"]]]
        for answers in invalid {
            do {
                _ = try PhonePlannerResponse.observation(from: response(answers: answers), questions: [question], frameID: frame)
                throw T.Failure.assertion("Malformed semantic answer was accepted")
            } catch is PhoneVisionError { }
        }
        let schema = try JSONSerialization.jsonObject(with: PhonePlannerResponse.schema(inspectOnly: true, questions: [question])) as! [String: Any]
        let properties = schema["properties"] as! [String: Any]
        try T.expect(properties["screen"] != nil && properties["answers"] != nil && properties["decision"] == nil,
                     "Semantic inspection allowed an unrelated action")
        try T.expect(PhoneTransactionCompiler.instructions.contains("including negation"), "Lexical-only prompting returned")
    }

    static func frameAndQuestionIsolation() throws {
        let frame = UUID()
        let decision = PhoneSemanticDecision(frameID: frame, question: question,
            answer: .init(selected: "ready", evidence: "App is visible."))
        try T.expect(decision.answer(for: question, frameID: UUID()) == nil, "Decision leaked to a different screenshot")
        var changed = question
        changed.options[0] = .init(id: "ready", description: "The app is closed.")
        try T.expect(decision.answer(for: changed, frameID: frame) == nil, "Changed condition reused an old answer")
        changed = question
        changed.options.removeFirst()
        let gated = decision.answer(for: changed, frameID: frame)
        try T.expect(gated != nil && gated?.selected == nil, "A rejected branch was executed or silently reclassified")
        changed = question
        changed.expectedText = "new query"
        try T.expect(decision.answer(for: changed, frameID: frame) == nil, "A text readback was reused for a different query")
    }

    static func textReadbackSchema() throws {
        var q = question
        q.expectedText = "mobile trading"
        for readback: Any in ["mobile trading", "mobile", "", NSNull()] {
            let parsed = try PhonePlannerResponse.observation(from: response(answers: [q.id:
                ["selected": "ready", "evidence": "Reading only the field.", "textReadback": readback]]), questions: [q], frameID: UUID())
            try T.expect(parsed.semanticDecisions?.first?.answer.textReadback == readback as? String, "Field transcription was changed or dropped")
        }
        for fields: [String: Any] in [["selected": "ready", "evidence": "visible"],
            ["selected": "ready", "evidence": "visible", "textReadback": 42],
            ["selected": "ready", "evidence": "visible", "textReadback": String(repeating: "a", count: 501)]] {
            do {
                _ = try PhonePlannerResponse.observation(from: response(answers: [q.id: fields]), questions: [q], frameID: UUID())
                throw T.Failure.assertion("Missing or invalid text readback accepted")
            } catch is PhoneVisionError { }
        }
        let schema = try JSONSerialization.jsonObject(with: PhonePlannerResponse.schema(inspectOnly: true, questions: [q])) as! [String: Any]
        let answers = (schema["properties"] as! [String: Any])["answers"] as! [String: Any]
        let fields = (answers["properties"] as! [String: Any])[q.id] as! [String: Any]
        try T.expect((fields["required"] as! [String]).contains("textReadback"), "Provider schema does not request field transcription")
    }

    static func textVerification(readback: String?, selected: String?, succeeds: Bool, fieldOCR: Bool = false) async throws {
        let rig = T.Rig()
        rig.plan = T.plan(command: .init(kind: .typeText, value: "mobile trading", destination: "", seconds: 0), phase: "search")
        rig.captureOverride = { try T.frame(after: $0) } // A fresh frame whose coarse pixels did not change.
        rig.readTextOverride = { frame, platform in
            .init(sourceID: frame.sourceID, capturedAt: frame.capturedAt, platform: platform, regions: [
                .init(text: "mobile trading", confidence: 0.99, bounds: .init(x: 0.2, y: fieldOCR ? 0.08 : 0.25, width: 0.4, height: 0.02))])
        }
        rig.evaluateOverride = { frame, questions in
            var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "The field is above suggested searches.", keyboardVisible: true)
            observation.semanticDecisions = questions.map { q in
                .init(frameID: frame.id, question: q, answer: .init(selected: q.expectedText == nil ? "go" : selected,
                    evidence: "Read the current field, not the matching suggestion.", textReadback: q.expectedText == nil ? nil : readback))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Text verification needed a second model call") }
        if succeeds {
            _ = try await rig.run()
            try T.expect(rig.captures == 2 && rig.records.last?.selected == "confirmed", "Correct field text was vetoed by missing OCR")
        } else {
            try await T.rejects { _ = try await rig.run() }
            try T.expect(rig.records.last?.selected != "confirmed" && rig.records.last?.verificationFailure != nil
                && rig.steps.contains { $0.detail.contains("Not verified:") }, "Rejected readback lacked a specific diagnostic")
        }
        try T.expect(rig.actions == [.typeText("mobile trading")] && rig.records.last?.textReadback == readback,
            "Unverified typing was blindly repeated or the readback was lost")
    }

    static func smallScreenChangeVerification() async throws {
        let rig = T.Rig()
        rig.plan = .init(version: 1, phases: [.init(id: "task", entry: "start", states: [
            .init(id: "start", maximumVisits: 3, branches: [.init(id: "go", condition: "The tab is visible.",
                command: .init(kind: .tap, value: "Reels tab", destination: "", seconds: 0), expected: "Reels results are selected.",
                next: "$done", signal: .resultsTabs, expectedSignal: .resultsTabs, expectedTab: "Reels")])])])
        rig.captureOverride = { try T.frame(after: $0) }
        rig.readTextOverride = { frame, platform in
            .init(sourceID: frame.sourceID, capturedAt: frame.capturedAt, platform: platform, regions: [
                .init(text: "mobile trading", confidence: 0.99, bounds: .init(x: 0.2, y: 0.08, width: 0.4, height: 0.02))])
        }
        rig.evaluateOverride = { frame, questions in
            var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "A small underline identifies the reel results.")
            observation.semanticDecisions = questions.map { q in
                .init(frameID: frame.id, question: q, answer: .init(selected: q.id.hasSuffix(".verify") ? "confirmed" : "go",
                    evidence: "The Reel results tab now has an underline.", input: q.inputs == nil ? nil : .init(branch: "go", x: 0.45, y: 0.2)))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Small UI change needed redundant classification") }
        _ = try await rig.run()
        try T.expect(rig.captures == 2 && rig.actions == [.tap(0.45, 0.2)] && rig.records.last?.selected == "confirmed",
            "Whole-screen pixels, missing OCR or a prose regex vetoed a model-verified tab change")
    }

    static func repairSearchText(succeeds: Bool, alreadyEntered: Bool = false, repairAbstains: Bool = false) async throws {
        let rig = T.Rig()
        let script = WarmUpScript(network: .instagram, activity: .watch, itemLimit: 1, duration: 300)
        let template = try Data(contentsOf: URL(fileURLWithPath: "Contracts/instagram-watch.json"))
        let compiled = try PhoneTransactionCompiler.watch(script: script, query: "mobile trading", template: template)
        let search = compiled.phases.first { $0.id == "search" }!
        rig.plan = .init(version: 1, phases: script.steps.map { step in
            step.id == .search ? .init(id: "search", entry: "field", states: search.states.filter { $0.id != "start" }) : T.plan(command: nil, phase: step.id.rawValue).phases[0]
        }, watchQuery: "mobile trading")
        try rig.plan.validate(script: script)
        rig.evaluateOverride = { frame, questions in
            if questions.first?.id.hasPrefix("open.") == true { throw CancellationError() }
            let typed = rig.actions.filter { $0 == .typeText("mobile trading") }.count
            var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false,
                evidence: "Instagram search field and suggestions are visible.", keyboardVisible: true)
            observation.semanticDecisions = questions.map { q in
                let choice = q.id.hasSuffix(".verify") ? "confirmed" : q.id == "search.field" ? (alreadyEntered ? "entered" : typed == 0 ? "empty" : repairAbstains ? "unknown" : "focused")
                    : q.id == "search.replace" ? "ready" : q.id == "search.typed" ? "suggestions"
                    : q.id == "search.results" ? "tabs" : "go"
                return .init(frameID: frame.id, question: q, answer: .init(selected: choice,
                    evidence: "Read the existing field before replacing text.", textReadback: q.expectedText == nil ? nil : (typed >= 2 && succeeds ? "mobile trading" : "mobile")))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Repair lost a batched answer") }
        // The terminal search action submits the query; stop there after proving local repair.
        rig.onPerform = { if $0 == .press(.enter) { throw CancellationError() } }
        try await T.rejects { _ = try await rig.run(workflow: .warmUp, script: script) }
        if alreadyEntered {
            try T.expect(rig.actions == [.press(.enter)] && rig.accountCalls == 1,
                "An already correct search field was cleared or retyped: \(rig.actions)")
            return
        }
        if repairAbstains {
            try T.expect(rig.actions == [.typeText("mobile trading")] && rig.accountCalls == 1,
                "An unreadable repair screen fell back to repeating account setup")
            return
        }
        try T.expect(rig.accountCalls == 1 && rig.actions.filter { $0 == .typeText("mobile trading") }.count == 2
            && rig.actions.filter { $0 == .press(.selectAll) }.count == 1
            && rig.steps.filter { $0.action == "Rechecking the search field" }.count == 1,
            "Typing recovery replayed account setup, appended text without selection, or exceeded its one repair budget: \(rig.actions)")
        try T.expect(rig.records.contains { $0.pending == "ready" && $0.selected == "confirmed" } == succeeds,
            "Partial text was accepted or successfully repaired text was rejected")
    }

    static func evaluatorUsesScreenshot() async throws {
        let frame = try T.frame(after: .distantPast)
        let row = AccountScreenPrompt.row(platform: "TikTok", ocrText: ["@fixture"])
        let q = PhoneTransactionQuestion(row)
        var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "Profile visible")
        observation.semanticDecisions = [.init(frameID: frame.id, question: q,
            answer: .init(selected: "profile", evidence: "Profile header is visible."))]
        let cached = PhoneSemanticEvaluator(frame: frame, observation: observation, request: { _, _ in
            throw T.Failure.assertion("Repeated a decision already returned with this screenshot")
        })
        let result = try await cached.evaluate(row)
        try T.expect(result.decision == .option("profile"), "Batched account classification was lost")
        observation.semanticDecisions = nil
        let fallback = PhoneSemanticEvaluator(frame: frame, observation: observation, request: { question, requestedFrame in
            try T.expect(requestedFrame.id == frame.id && question.id == q.id, "Fallback lost its screenshot or question")
            return .init(selected: nil, evidence: "Profile is ambiguous.")
        })
        let abstention = try await fallback.evaluate(row)
        try T.expect(abstention.decision == .uncertain, "Fallback ignored LLM abstention")
    }

    static func batchedRunner() async throws {
        let rig = T.Rig()
        var requests = 0
        rig.evaluateOverride = { frame, questions in
            requests += 1
            var observation = PhoneScreenObservation(state: .home, appCardsVisible: false, evidence: "Home is visible")
            observation.semanticDecisions = questions.map {
                .init(frameID: frame.id, question: $0,
                    answer: .init(selected: $0.id.hasSuffix(".verify") ? "confirmed" : "go", evidence: "Home is visible."))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Inspection was followed by a redundant classification request") }
        _ = try await rig.run()
        try T.expect(rig.actions == [.home] && requests == 2 && rig.questions.isEmpty,
                     "Action and verification did not use one LLM request per fresh screen")
        try T.expect(rig.records.allSatisfy { $0.source == .llm && $0.probabilities == nil && $0.margin == nil },
                     "Batched LLM decisions fabricated classifier scores")
        try T.expect(rig.records.allSatisfy { $0.decisionEvidence == "Home is visible." }, "Decision evidence was not journaled")
    }

    static func abstentionOverridesShortcut() async throws {
        let rig = T.Rig()
        rig.stepLimit = 1
        rig.plan = .init(version: 1, phases: [.init(id: "task", entry: "start", states: [
            .init(id: "start", maximumVisits: 3, branches: [
                .init(id: "go", condition: "Home is visible.", command: nil, expected: "", next: "$done", requiredScreens: [.home])])])])
        rig.evaluateOverride = { frame, questions in
            var observation = PhoneScreenObservation(state: .home, appCardsVisible: false, evidence: "Home may be visible.")
            observation.semanticDecisions = questions.map { .init(frameID: frame.id, question: $0,
                answer: .init(selected: nil, evidence: "The screen is ambiguous.")) }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Abstention triggered another model request") }
        try await T.rejects { _ = try await rig.run() }
        try T.expect(rig.actions.isEmpty && rig.records.first?.source == .llm && rig.records.first?.selected == nil,
                     "A local routing shortcut overrode the LLM's abstention")
    }

    static func nextStateReusesVerifiedFrame() async throws {
        let rig = T.Rig()
        rig.plan = .init(version: 1, phases: [.init(id: "task", entry: "start", states: [
            .init(id: "start", maximumVisits: 3, branches: [
                .init(id: "go", condition: "The app is visible.", command: .init(kind: .home, value: "", destination: "", seconds: 0),
                    expected: "Home is visible.", next: "finish")]),
            .init(id: "finish", maximumVisits: 3, branches: [
                .init(id: "done", condition: "Home is visible.", command: nil, expected: "", next: "$done")])])])
        var requests = 0
        rig.evaluateOverride = { frame, questions in
            requests += 1
            var observation = PhoneScreenObservation(state: .home, appCardsVisible: false, evidence: "Home is visible.")
            observation.semanticDecisions = questions.map { question in
                let selected = question.id.hasSuffix(".verify") ? "confirmed" : question.id.hasSuffix(".finish") ? "done" : "go"
                return .init(frameID: frame.id, question: question, answer: .init(selected: selected, evidence: "Home is visible."))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Next-state answer was not reused") }
        _ = try await rig.run()
        try T.expect(requests == 2 && rig.captures == 2 && rig.actions == [.home],
                     "Verification and the following observation-only state needed separate screenshots or model requests")
    }

    static func groundingValidation() throws {
        var q = question
        q.inputs = ["ready": .init(kind: .tap, value: "Profile", destination: "", seconds: 0)]
        let input: [String: Any] = ["branch": "ready", "x": 0.8, "y": 0.9, "endX": NSNull(), "endY": NSNull()]
        func parse(_ value: Any, selected: Any = "ready") throws -> PhoneScreenObservation {
            try PhonePlannerResponse.observation(from: response(answers: [q.id: ["selected": selected, "evidence": "Profile tab visible.", "input": value]]), questions: [q], frameID: UUID())
        }
        let parsed = try parse(input)
        try T.expect(parsed.semanticDecisions?.first?.answer.input?.x == 0.8, "Coordinates were dropped")
        _ = try parse(NSNull())
        var invalid = input; invalid["x"] = 1.5
        var unknown = input; unknown["branch"] = "delete"
        var extra = input; extra["text"] = "unexpected"
        for value in [invalid, unknown, extra] {
            do { _ = try parse(value); throw T.Failure.assertion("Invalid input accepted") }
            catch is PhoneVisionError { }
        }
        do { _ = try parse(input, selected: NSNull()); throw T.Failure.assertion("Abstention supplied executable input") }
        catch is PhoneVisionError { }
        let unidentified = try JSONSerialization.data(withJSONObject: [
            "screen": ["state": "unknown", "appCardsVisible": false, "evidence": "Unreadable screen."],
            "answers": [q.id: ["selected": "ready", "evidence": "Guessed control.", "input": input]]])
        do {
            _ = try PhonePlannerResponse.observation(from: unidentified, questions: [q], frameID: UUID())
            throw T.Failure.assertion("Combined response bypassed navigation validation on an unknown screen")
        } catch is PhoneVisionError { }
    }

    static func pipeline() -> PhoneTransactionPlan {
        .init(version: 1, phases: [.init(id: "task", entry: "intro", states: [
            .init(id: "intro", maximumVisits: 3, branches: [
                .init(id: "ready", condition: "The app is visible.", command: nil, expected: "", next: "first")]),
            .init(id: "first", maximumVisits: 3, branches: [
                .init(id: "go", condition: "Profile is visible.", command: .init(kind: .tap, value: "Profile", destination: "", seconds: 0), expected: "The profile is open.", next: "second")]),
            .init(id: "second", maximumVisits: 3, branches: [
                .init(id: "go", condition: "Search is visible.", command: .init(kind: .tap, value: "Search", destination: "", seconds: 0), expected: "Search is open.", next: "$done")])])])
    }

    static func groundedObservation(_ frame: PhoneScreenFrame, questions: [PhoneTransactionQuestion], fail: Bool = false) -> PhoneScreenObservation {
        var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "The requested control is visible.")
        observation.semanticDecisions = questions.map { q in
            let selected = q.id.hasSuffix(".verify") ? (fail ? "failed" : "confirmed") : q.id.hasSuffix(".intro") ? "ready" : "go"
            let input: PhoneGroundedInput? = q.inputs?["go"] == nil ? nil : .init(branch: "go", x: q.id.hasSuffix(".first") ? 0.8 : 0.1, y: 0.9)
            return .init(frameID: frame.id, question: q, answer: .init(selected: selected, evidence: "Visible control.", input: input))
        }
        return observation
    }

    static func groundedPipeline() async throws {
        let rig = T.Rig(); rig.plan = pipeline()
        rig.evaluateOverride = { groundedObservation($0, questions: $1) }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Redundant branch request") }
        _ = try await rig.run()
        try T.expect(rig.captures == 3 && rig.locatorCalls == 0 && rig.actions == [.tap(0.8, 0.9), .tap(0.1, 0.9)],
                     "Two taps should use three observations, zero locator requests, and no initial no-op request")
        try T.expect(rig.metrics?.visionCalls == 3 && rig.metrics?.locationCalls == 0 && rig.metrics?.reusedObservations == 2,
                     "Metrics did not distinguish reused decisions from model requests")
    }

    static func failedVerificationDoesNotExecuteProposal() async throws {
        let rig = T.Rig(); rig.plan = pipeline(); rig.stepLimit = 3
        rig.evaluateOverride = { groundedObservation($0, questions: $1, fail: !rig.actions.isEmpty) }
        try await T.rejects { _ = try await rig.run() }
        try T.expect(rig.actions == [.tap(0.8, 0.9)] && rig.locatorCalls == 0,
                     "A failed postcondition executed the proposed next input")
    }

    static func observationScheduling() throws {
        let now = Date()
        var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "Loading.")
        observation.nextObservationSeconds = 10
        try T.expect(PhoneVisualRunner.observationDelay(observation, capturedAt: now, fallback: 1, now: now) == 3,
                     "Loading delay was not bounded")
        observation.video = .init(creator: "a", caption: "b", progress: 0.3, durationSeconds: 30, playing: true)
        try T.expect(PhoneVisualRunner.observationDelay(observation, capturedAt: now.addingTimeInterval(-8), fallback: 1, now: now) == 2,
                     "Model latency was added to the requested playback wait")
        try T.expect(PhoneVisualRunner.observationDelay(observation, capturedAt: now.addingTimeInterval(-15), fallback: 1, now: now) == 0,
                     "An overdue observation still waited")
    }

    static func localPlaybackSampling() async throws {
        let rig = T.Rig()
        rig.plan = .init(version: 1, phases: [.init(id: "consume", entry: "playback", states: [
            .init(id: "playback", maximumVisits: 10, branches: [
                .init(id: "playing", condition: "The video plays.", command: .init(kind: .wait, value: "", destination: "", seconds: 3), expected: "The video plays.", next: "playback"),
                .init(id: "complete", condition: "Playback completed.", command: nil, expected: "", next: "$done")], check: .playback)])])
        var requests = 0
        rig.evaluateOverride = { frame, questions in
            requests += 1
            var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: "The same video is playing.")
            observation.video = .init(creator: "creator", caption: "A clear moving chart", progress: nil, durationSeconds: 4, playing: true)
            observation.nextObservationSeconds = 4
            observation.semanticDecisions = questions.map { .init(frameID: frame.id, question: $0, answer: .init(selected: "playing", evidence: "Video plays.")) }
            return observation
        }
        rig.readTextOverride = { frame, platform in
            let elapsed = (rig.captures - 1) % 5
            return .init(sourceID: frame.sourceID, capturedAt: frame.capturedAt, platform: platform, regions: [
                .init(text: "0:0\(elapsed)/0:04", confidence: 0.99, bounds: .init(x: 0.1, y: 0.9, width: 0.3, height: 0.03)),
                .init(text: "@creator", confidence: 0.99, bounds: .init(x: 0.1, y: 0.7, width: 0.3, height: 0.03)),
                .init(text: "A clear moving chart", confidence: 0.99, bounds: .init(x: 0.1, y: 0.8, width: 0.3, height: 0.03))])
        }
        _ = try await rig.run()
        try T.expect(requests == 2 && rig.actions.isEmpty && (rig.metrics?.localPlaybackSamples ?? 0) >= 3,
                     "Playback polling needed extra LLM decisions or sent an input: \(requests) requests, \(rig.metrics?.localPlaybackSamples ?? 0) samples")
    }

    /// Reported live failure: Reel -> Meta AI results -> conversation -> tab bar -> own profile.
    static func instagramNestedAccountNavigation() async throws {
        let rig = T.Rig()
        let script = WarmUpScript(network: .instagram, activity: .watch, itemLimit: 1, duration: 300)
        let account = try PhoneTransactionCompiler.accountPhase(script: script)
        rig.plan = .init(version: 1, phases: [account] + script.steps.dropFirst().map { T.plan(command: nil, phase: $0.id.rawValue).phases[0] })
        rig.evaluateOverride = { frame, questions in
            if rig.accountCalls > 0 { throw CancellationError() }
            let page = rig.actions.count
            let evidence = ["Instagram is open on a Reel. A back arrow is visible; bottom tabs are hidden.",
                "Instagram day trading results: two-column video grid, back arrow, Ask a follow up field; no bottom tabs.",
                "Instagram Meta AI conversation with a back arrow and a message composer; no bottom tabs.",
                "Instagram Explore has bottom navigation icons including the profile avatar.",
                "Instagram own profile: @fixture, Edit profile and Share profile."][min(page, 4)]
            var observation = PhoneScreenObservation(state: .foregroundApp, appCardsVisible: false, evidence: evidence)
            if page == 0 { observation.video = .init(creator: "401kthief", caption: "Day trading", progress: 0.3, durationSeconds: 30, playing: true) }
            observation.semanticDecisions = questions.map { q in
                let candidate = q.id.hasSuffix(".verify") ? "confirmed" : q.id == "account.start" ? "opened"
                    : q.id == "account.profile" ? (page < 3 ? "back" : page == 3 ? "tabs" : "profile")
                    : q.id == "account.profileName" ? "readable"
                    : q.id == "account.verifyAccount" ? "matches" : "go"
                let selected = q.options.contains { $0.id == candidate } ? candidate : nil
                let input: PhoneGroundedInput? = selected.flatMap { selection in
                    q.inputs?[selection].map { _ in .init(branch: selection, x: selection == "back" ? 0.08 : 0.9, y: selection == "back" ? 0.09 : 0.95) }
                }
                return .init(frameID: frame.id, question: q, answer: .init(selected: selected, evidence: evidence, input: input))
            }
            return observation
        }
        rig.readTextOverride = { frame, platform in
            let labels = rig.actions.count < 4 ? ["day trading", "Ask a follow up..."] : ["@fixture", "Edit profile", "Share profile"]
            return .init(sourceID: frame.sourceID, capturedAt: frame.capturedAt, platform: platform,
                regions: labels.enumerated().map { .init(text: $0.element, confidence: 0.99,
                    bounds: .init(x: 0.1, y: 0.15 + Double($0.offset) * 0.08, width: 0.5, height: 0.03)) })
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Nested navigation lost a combined decision") }
        try await T.rejects { _ = try await rig.run(workflow: .warmUp, script: script) }
        try T.expect(rig.actions == [.tap(0.08, 0.09), .tap(0.08, 0.09), .tap(0.08, 0.09), .tap(0.9, 0.95)]
            && rig.accountCalls == 1 && rig.locatorCalls == 0,
            "Instagram could not navigate from nested non-video pages to the verified account: \(rig.actions)")
    }

    static func verifiedHomeNavigation(menuOpens: Bool, switcher: Bool = false) async throws {
        let rig = T.Rig()
        rig.plan = .init(version: 1, phases: [.init(id: "launch", entry: "start",
            states: PhoneTransactionCompiler.launchStates(app: "Instagram", opened: "$done"))])
        rig.evaluateOverride = { frame, questions in
            let stage = menuOpens ? rig.actions.count : 0
            let state: PhoneScreenObservation.State = stage == 0 && switcher ? .appSwitcher : stage == 1 ? .assistiveTouch : stage == 2 ? .home : .foregroundApp
            let evidence = [switcher ? "App Switcher with an Instagram preview card." : "Safari is open on a news page.", "AssistiveTouch menu with a Home control.",
                "Home Screen with Instagram in the Dock.", "Instagram is open in the foreground."][min(stage, 3)]
            var observation = PhoneScreenObservation(state: state, appCardsVisible: state == .appSwitcher, evidence: evidence)
            observation.semanticDecisions = questions.map { q in
                let selected: String? = q.id.hasSuffix(".verify") ? (menuOpens ? "confirmed" : "failed")
                    : q.id.hasSuffix(".start") ? "app" : q.id.hasSuffix(".homeMenu") ? (stage == 1 ? "menu" : nil)
                    : q.id.hasSuffix(".launcher") ? (stage == 2 ? "present" : nil) : nil
                let input: PhoneGroundedInput? = selected.flatMap { selection in
                    q.inputs?[selection].map { _ in .init(branch: selection, x: stage == 1 ? 0.5 : 0.8, y: stage == 1 ? 0.55 : 0.92) }
                }
                return .init(frameID: frame.id, question: q, answer: .init(selected: selected, evidence: evidence, input: input))
            }
            return observation
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Home navigation issued an extra model request") }
        if menuOpens {
            _ = try await rig.run()
            try T.expect(rig.actions == [.press(.assistiveTouch), .tap(0.5, 0.55), .tap(0.8, 0.92)] && rig.captures == 4,
                         "Home navigation did not independently verify menu, Home and app: \(rig.actions)")
        } else {
            try await T.rejects { _ = try await rig.run() }
            try T.expect(rig.actions == [.press(.assistiveTouch)], "A failed menu opening repeated input or tapped an invisible Home control")
        }
    }

    struct PickerScorer: SemanticIfEvaluating {
        let selected: String
        func evaluate(_ row: SemanticIfRow) async throws -> SemanticIfResult {
            .init(selected: selected, evidence: "The current-account checkmark identifies this row.")
        }
    }

    static func instagramDropdownAccount(selected: String) async throws {
        let rig = T.Rig()
        let script = WarmUpScript(network: .instagram, activity: .watch, itemLimit: 1, duration: 300)
        rig.plan = .init(version: 1, phases: [try PhoneTransactionCompiler.accountPhase(script: script)]
            + script.steps.dropFirst().map { T.plan(command: nil, phase: $0.id.rawValue).phases[0] })
        func labels() -> [String] {
            rig.actions.count == 1 ? ["toptopnonsto...", "toptopnonstop99", "other.account", "Add account"]
                : ["toptopnonsto...", "Edit profile", "Share profile"]
        }
        rig.evaluateOverride = { frame, questions in
            if rig.actions.count >= 2, questions.first?.id.hasPrefix("search.") == true { throw CancellationError() }
            let expanded = rig.actions.count == 1
            let evidence = expanded ? "Instagram username dropdown shows two account rows with a current-account checkmark."
                : "Instagram own profile with truncated header toptopnonsto..., Edit profile and Share profile."
            var observation = PhoneScreenObservation(state: expanded ? .dialog : .foregroundApp, appCardsVisible: false, evidence: evidence)
            observation.semanticDecisions = questions.map { q in
                let candidate = q.id.hasSuffix(".verify") ? "confirmed" : q.id == "account.start" ? "opened"
                    : q.id == "account.profile" ? "profile" : q.id == "account.profileName" ? (expanded ? "picker" : "clipped")
                    : q.id == "account.closeDropdown" ? (expanded ? "open" : "closed") : "unknown"
                let choice = q.options.contains { $0.id == candidate } ? candidate : nil
                let input: PhoneGroundedInput? = choice.flatMap { choice in
                    q.inputs?[choice].map { _ in .init(branch: choice, x: expanded ? 0.1 : 0.5, y: expanded ? 0.3 : 0.09) }
                }
                return .init(frameID: frame.id, question: q, answer: .init(selected: choice, evidence: evidence, input: input))
            }
            return observation
        }
        rig.readTextOverride = { frame, platform in
            .init(sourceID: frame.sourceID, capturedAt: frame.capturedAt, platform: platform, regions: labels().enumerated().map {
                .init(text: $0.element, confidence: 0.99, bounds: .init(x: 0.2, y: 0.07 + Double($0.offset) * 0.2, width: 0.5, height: 0.03))
            })
        }
        rig.accountOverride = { _, observation, picker in
            try T.expect(picker, "The clipped profile was compared before opening its dropdown")
            return try await WarmUpAccountClassifier.classify(regions: labels().enumerated().map {
                .init(text: $0.element, confidence: 0.99, bounds: .init(x: 0.2, y: 0.07 + Double($0.offset) * 0.2, width: 0.5, height: 0.03))
            }, platform: "Instagram", accountLocation: "dropdown", handle: "toptopnonstop99",
                scorer: PickerScorer(selected: selected), observation: observation, accountPicker: picker)
        }
        rig.classifyOverride = { _ in throw T.Failure.assertion("Dropdown navigation lost its combined decision") }
        try await T.rejects { _ = try await rig.run(workflow: .warmUp, script: script) }
        if selected == "row0" {
            try T.expect(rig.actions == [.tap(0.5, 0.09), .tap(0.1, 0.3)] && rig.accountCalls == 1
                && rig.records.contains { $0.state == "closeDropdown" && $0.pending == "open" && $0.selected == "confirmed" },
                "The full selected username was not verified and the dropdown safely closed: \(rig.actions)")
        } else {
            try T.expect(rig.actions == [.tap(0.5, 0.09)] && rig.accountCalls == 2 && Set(rig.accountFrames).count == 2
                && !rig.records.contains { $0.phase == "search" || $0.selected == "matches" },
                "An unselected matching username passed, or a mismatch was confirmed twice on one screenshot")
        }
        try T.expect(rig.locatorCalls == 0 && !rig.records.contains { $0.selected == "dismiss" },
            "Generic popup recovery intercepted the account dropdown")
    }
}
