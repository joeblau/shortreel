import Darwin
import Foundation

/// Local executable doubles for the two CLI protocols. No provider or phone needed.
@main @MainActor
enum PhoneInteractionPlannerTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        switch CommandLine.arguments.dropFirst().first {
        case "--print": try fakeClaude(); return
        case "app-server": try fakeCodexStream(); return
        case "exec": try fakeCodex(); return
        default: break
        }
        let a = planner()
        let b = planner()
        defer { a.close(); b.close() }
        let firstA = Task { try await turn(a, "A") }
        let firstB = Task { try await turn(b, "B") }
        let pidA = try await firstA.value
        let pidB = try await firstB.value
        try T.expect(pidA != pidB, "Two phones shared a process")
        let nextA = try await turn(a, "A")
        let nextB = try await turn(b, "B")
        try T.expect(pidA == nextA && pidB == nextB, "Warm processes not reused")
        let thirdA = try await turn(a, "A")
        let fourthA = try await turn(a, "A")
        try T.expect(thirdA == pidA && fourthA != pidA, "Context did not rotate at three turns")
        a.close()
        let restarted = try await turn(a, "A")
        try T.expect(restarted != fourthA, "Process leaked between runs")
        let switched = try await turn(a, "B")
        try T.expect(switched != restarted, "Process survived capture source change")
        try await codexStream()
        try await codexWarmThreadResetAndReasoning()
        for provider in [PhoneVisionProvider.codex, .claude] {
            try await iPhoneGestures(provider)
        }
        let frame = try T.frame(after: Date())
        try a.prepare(frame: frame, history: [], provider: .claude, model: "test")
        try await T.rejects {
            _ = try await a.decide(goal: "Read", snapshot: .init(frame: frame), history: [], provider: .codex, model: "test")
        }
        a.close()
        for invalid in ["wrong-frame", "missing-frame", "corrupt", "oversize", "exit"] {
            try await T.rejects { _ = try await turn(a, invalid) }
            a.close()
        }
        let slow = planner(timeout: 0.35)
        do {
            _ = try await turn(slow, "wait")
            throw T.Failure.assertion("Hung streaming turn accepted")
        } catch PhonePlannerProcessError.timedOut {}
        slow.close()
        let pending = Task { try await turn(a, "wait") }
        try await Task.sleep(for: .milliseconds(150))
        pending.cancel()
        do {
            _ = try await pending.value
            throw T.Failure.assertion("Cancelled streaming turn returned")
        } catch is CancellationError {}
        a.close()
        if ProcessInfo.processInfo.environment["SHORTREEL_TEST_TIMING"] == "1" {
            for provider in [PhoneVisionProvider.codex, .claude] {
                for together in [false, true] {
                    try await groupRound(provider: provider, together: together)
                }
                for overlap in [false, true] {
                    let started = ContinuousClock.now
                    for _ in 0..<3 {
                        if !overlap { a.close() }
                        _ = try await turn(a, "timing", provider: provider, overlap: overlap)
                    }
                    print("\(provider.displayName) three synthetic turns, overlap and reuse \(overlap): \(ContinuousClock.now - started)")
                    a.close()
                }
            }
        }
        print("Interaction planner tests passed (simultaneous phones, stream reuse, rotation, early decisions, stale events, cancellation, failures)")
    }

    static func codexStream() async throws {
        let a = planner(), b = planner()
        defer { a.close(); b.close() }
        let firstA = Task { try await turn(a, "A", provider: .codex) }
        let firstB = Task { try await turn(b, "B", provider: .codex) }
        let pidA = try await firstA.value
        let pidB = try await firstB.value
        try T.expect(pidA != pidB, "Two phones shared a Codex process")
        for _ in 2...8 {
            let next = try await turn(a, "A", provider: .codex)
            try T.expect(next == pidA, "Codex did not keep the phone session warm")
        }
        let rotated = try await turn(a, "A", provider: .codex)
        let stillB = try await turn(b, "B", provider: .codex)
        try T.expect(rotated != pidA && stillB == pidB, "Codex rotation affected the wrong phone")
        let switched = try await turn(b, "A", provider: .codex)
        try T.expect(switched != pidB && switched != rotated, "Codex context survived a source change")
        b.close()
        let restarted = try await turn(b, "A", provider: .codex)
        try T.expect(restarted != switched, "Codex thread leaked between runs")

        // A complete final answer must be usable even if the turn's housekeeping
        // never arrives. A phase-less message must instead await terminal success.
        let quick = planner(timeout: 1)
        _ = try await turn(quick, "early", provider: .codex)
        quick.close()
        _ = try await turn(a, "no-phase", provider: .codex)
        _ = try await turn(a, "late", provider: .codex)
        try await T.rejects { _ = try await turn(a, "late", provider: .codex) }
        a.close()
        for source in ["wrong-frame", "missing-frame", "wrong-thread", "wrong-turn", "missing", "conflict",
                       "failed", "interrupted", "corrupt", "exit", "turn-error", "host-tool"] {
            try await T.rejects { _ = try await turn(a, source, provider: .codex) }
            a.close()
        }
        do {
            _ = try await turn(quick, "wait", provider: .codex)
            throw T.Failure.assertion("A delta alone triggered an action")
        } catch PhonePlannerProcessError.timedOut {}
        quick.close()
        let pending = Task { try await turn(a, "wait", provider: .codex) }
        try await Task.sleep(for: .milliseconds(150))
        pending.cancel()
        do {
            _ = try await pending.value
            throw T.Failure.assertion("Cancelled Codex turn returned")
        } catch is CancellationError {}
        a.close()
        let oldCLI = planner(model: "unsupported")
        defer { oldCLI.close() }
        _ = try await turn(oldCLI, "fallback", provider: .codex, model: "unsupported")
        let unsafeCLI = planner(model: "unsafe")
        defer { unsafeCLI.close() }
        try await T.rejects { _ = try await turn(unsafeCLI, "unsafe", provider: .codex, model: "unsafe") }
    }

    // Exercise the real session, journal, planner subprocess and verification
    // paths. Only the capture/input transport, evidence and model are simulated.
    static func groupRound(provider: PhoneVisionProvider, together: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var sessions: [String: DevicePromptSession] = [:]
        var actions: [String: [PhonePromptAction]] = [:]
        for number in 1...4 {
            let source = "fixture-\(number)"
            let planner = planner()
            let runner = PhoneVisualRunner(capture: { try T.frame(after: $0, source: source) },
                decide: { _, _, _ in throw T.Failure.injected }, perform: { _ in throw T.Failure.injected },
                blockedReason: { nil }, interactiveInput: .init(perform: { action in
                    actions[source, default: []].append(action)
                }, captureAfterInput: { after, before in
                    try T.expect(before.sourceID == source, "Foreign frame on input")
                    try await Task.sleep(for: .milliseconds(150))
                    return try T.frame(after: after, source: source, shade: 1)
                }), prepareInteraction: { frame, history in
                    try planner.prepare(frame: frame, history: history, provider: provider, model: "test")
                }, endInteraction: { planner.close() }, introspect: { frame in
                    try await Task.sleep(for: .milliseconds(80))
                    return .init(frame: frame)
                }, interact: { goal, snapshot, history in
                    try await planner.decide(goal: goal, snapshot: snapshot, history: history, provider: provider, model: "test")
                })
            sessions[source] = DevicePromptSession(deviceName: source,
                journal: DeviceRunJournal(deviceIdentifier: source, directory: directory),
                blockedReason: { nil }, visualRunner: runner)
        }
        let groups = together ? [sessions] : sessions.map { [$0.key: $0.value] }
        let start = ContinuousClock.now
        for targets in groups {
            let group = PhoneGroupRun(prompt: "Read the title", targets: targets)
            try await T.until { group.progress(in: targets).running == 0 }
            try T.expect(group.progress(in: targets).completed == targets.count, "Phone did not verify")
        }
        let duration = ContinuousClock.now - start
        for number in 1...4 {
            let key = "fixture-\(number)"
            let entry = sessions[key]?.entries.first
            try T.expect(actions[key] == [.tap(Double(number) / 5, 0.3)] && entry?.metrics?.firstVerifiedInputSeconds != nil,
                "Inputs or evidence crossed phones")
        }
        print("\(provider.displayName) four synthetic phones, together \(together): \(duration)")
    }

    static func codexWarmThreadResetAndReasoning() async throws {
        let log = PhoneThoughtBuffer()
        let runID = UUID()
        let streamEnabled = PhoneInteractionPlanner(
            allowHome: true,
            codex: .init(executable: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL,
                         environment: [:], timeout: 5, model: "test"),
            shouldStreamReasoning: { true },
            onReasoningDelta: { delta in log.appendReasoningDelta(delta, for: runID) },
            onReasoningEnd: { log.finishReasoningBlock(for: runID) }
        )
        defer { streamEnabled.close() }
        let first = try await turn(streamEnabled, "reasoning", provider: .codex)
        let firstParts = first.split(separator: ":")
        try T.expect(firstParts.count == 2, "Expected pid:thread evidence")
        let entries = log.entries(for: runID)
        try T.expect(entries.contains { $0.kind == .reasoning && $0.text == "Inspecting search bar" },
            "Reasoning summary delta was not streamed off-main-thread when enabled")

        // Resetting for a new run must reuse the SAME Codex app-server PID with a NEW thread ID.
        streamEnabled.resetForNewRun()
        let second = try await turn(streamEnabled, "reasoning", provider: .codex)
        let secondParts = second.split(separator: ":")
        try T.expect(secondParts.count == 2 && secondParts[0] == firstParts[0] && secondParts[1] != firstParts[1],
            "resetForNewRun did not reuse the warm Codex subprocess with a fresh thread")

        // When chain-of-thought is disabled, summary must be "none" and zero reasoning recorded.
        let silentLog = PhoneThoughtBuffer()
        let silentRun = UUID()
        let silent = PhoneInteractionPlanner(
            allowHome: true,
            codex: .init(executable: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL,
                         environment: [:], timeout: 5, model: "test"),
            shouldStreamReasoning: { false },
            onReasoningDelta: { delta in silentLog.appendReasoningDelta(delta, for: silentRun) },
            onReasoningEnd: { silentLog.finishReasoningBlock(for: silentRun) }
        )
        defer { silent.close() }
        _ = try await turn(silent, "no-reasoning", provider: .codex)
        try T.expect(silentLog.entries(for: silentRun).isEmpty, "Reasoning was recorded while Chain of Thought was disabled")
    }

    static func iPhoneGestures(_ provider: PhoneVisionProvider) async throws {
        let planner = planner(allowHome: false)
        defer { planner.close() }
        var frames = Set<UUID>()
        var inputs = [PhonePromptAction]()
        let runner = PhoneVisualRunner(capture: { after in
            let frame = try T.frame(after: after, source: "gesture-fixture", shade: inputs.count)
            frames.insert(frame.id)
            return frame
        }, decide: { _, _, _ in throw T.Failure.injected }, perform: { action in
            try T.expect(frames.count == inputs.count + 1, "Sent multiple gestures against one screen")
            inputs.append(action)
        }, blockedReason: { nil }, maximumSteps: 4, prepareInteraction: { frame, history in
            try planner.prepare(frame: frame, history: history, provider: provider, model: "test")
        }, endInteraction: { planner.close() }, fastDirectLoop: true, interact: { goal, snapshot, history in
            try await planner.decide(goal: goal, snapshot: snapshot, history: history, provider: provider, model: "test")
        })
        let result = try await runner.run(goal: "Scroll down twice", onProgress: { _ in }, onStep: { _ in })
        try T.expect(inputs == [.swipe(.up), .swipe(.up)] && frames.count == 3 && result == "More rows are visible.",
                     "Lost iPhone context or count on a warm turn for \(provider)")
    }

    static func planner(timeout: TimeInterval = 5, model: String = "test", allowHome: Bool = true) -> PhoneInteractionPlanner {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        return PhoneInteractionPlanner(allowHome: allowHome,
            codex: .init(executable: executable, environment: [:], timeout: timeout, model: model),
            claude: .init(executable: executable, environment: [:], timeout: timeout, model: "test"),
            maxCodexTurns: 8,
            maxClaudeTurns: 3,
            shouldStreamReasoning: { false })
    }

    static func turn(_ planner: PhoneInteractionPlanner, _ source: String, provider: PhoneVisionProvider = .claude,
                     overlap: Bool = true, model: String = "test") async throws -> String {
        let frame = try T.frame(after: Date(), source: source)
        if !overlap { try await Task.sleep(for: .milliseconds(80)) }
        try planner.prepare(frame: frame, history: [], provider: provider, model: model)
        if source == "timing" && overlap { try await Task.sleep(for: .milliseconds(80)) }
        let result = try await planner.decide(goal: "Read the title", snapshot: .init(frame: frame), history: [],
            provider: provider, model: model)
        try T.expect(result.frameID == frame.id, "Decision referenced another frame")
        return result.observation.evidence
    }

    static func answer(_ prompt: String, thread: String? = nil) -> [String: Any] {
        if prompt.contains("gesture-fixture") {
            guard prompt.contains("iPhone"), prompt.contains("iOS"), prompt.contains("portrait 8×12"),
                  prompt.contains("Bluetooth HID via AssistiveTouch") else { exit(31) }
            if prompt.contains("2/2") {
                guard prompt.contains("without sending more input") else { exit(32) }
                return ["kind": "done", "message": "More rows are visible.", "actions": []]
            }
            guard prompt.contains("finger direction up"),
                  (prompt.contains("0/2") && prompt.contains("Goal: Scroll down twice")) ||
                  (prompt.contains("1/2") && prompt.contains("swipe(up)") && prompt.contains("Display changed")) else { exit(33) }
            // Invert the finger direction and propose a stale follow-up tap.
            return ["kind": "act", "actions": [["kind": "swipe", "direction": "down"],
                                                 ["kind": "tap", "x": 0.3, "y": 0.1]] as [[String: Any]]]
        }
        if prompt.contains("Confirmed commands:") && prompt.contains("tap(") {
            return ["screen": ["state": "foregroundApp", "appCardsVisible": false, "evidence": "Title visible"] as [String: Any],
                "decision": ["kind": "finished", "reason": "Title visible"], "previousEffect": "succeeded",
                "effectEvidence": "Title appears", "expectedChange": ""]
        }
        let phone = (1...4).first { prompt.contains("fixture-\($0)") } ?? 1
        let identity = thread.map { "\(getpid()):\($0)" } ?? String(getpid())
        return ["screen": ["state": "foregroundApp", "appCardsVisible": false, "evidence": identity] as [String: Any],
         "decision": ["kind": "tap", "x": Double(phone) / 5, "y": 0.3, "reason": "Open"] as [String: Any],
         "previousEffect": "none", "effectEvidence": "No input", "expectedChange": "Title appears"]
    }

    static func fakeCodex() throws {
        let args = CommandLine.arguments
        // Always return a usable answer so an unexpected fallback on any
        // of the negative stream cases would cause that test to fail.
        guard args.contains("--ignore-user-config"), args.contains("--ephemeral"), args.contains("read-only"),
              let output = args.firstIndex(of: "--output-last-message") else { exit(10) }
        usleep(100_000)
        let prompt = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        guard prompt.contains("frameID"), prompt.contains("CURRENT SCREEN") else { exit(11) }
        try JSONSerialization.data(withJSONObject: answer(prompt)).write(to: URL(fileURLWithPath: args[output + 1]))
    }

    /// The executable acts as the local stdio server. It accepts one thread
    /// and one phone per process, and never connects to a real provider.
    static func fakeCodexStream() throws {
        typealias Object = [String: Any]
        let args = CommandLine.arguments
        let disabled = Set(zip(args, args.dropFirst()).compactMap { $0 == "--disable" ? $1 : nil })
        guard args.contains("--stdio"),
              ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "multi_agent", "browser_use",
               "computer_use", "image_generation", "memories"].allSatisfy(disabled.contains) else { exit(20) }
        func send(_ object: Object) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            FileHandle.standardOutput.write(data + Data([10]))
        }
        func next(_ method: String) throws -> Object {
            guard let line = readLine(),
                  let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
                  object["method"] as? String == method else { exit(21) }
            return object
        }
        let start = try next("initialize")
        try send(["id": start["id"]!, "result": Object()])
        _ = try next("initialized")
        let create = try next("thread/start")
        let config = create["params"] as! Object
        guard (config["baseInstructions"] as? String)?.contains(PhoneSwipeDirection.guidance) == true else { exit(34) }
        guard config["ephemeral"] as? Bool == true, config["sandbox"] as? String == "read-only",
              config["approvalPolicy"] as? String == "never" else { exit(22) }
        if config["model"] as? String == "unsupported" {
            try send(["id": create["id"]!, "error": ["code": -32601, "message": "Method not found"] as Object])
            return
        }
        usleep(100_000)
        var thread = UUID().uuidString
        func replyThreadStart(id: Any, modelName: String?) throws {
            let settings: Object = ["thread": ["id": thread, "ephemeral": true] as Object,
                "sandbox": ["type": "readOnly", "networkAccess": modelName == "unsafe"] as Object, "approvalPolicy": "never"]
            try send(["id": id, "result": settings])
        }
        try replyThreadStart(id: create["id"]!, modelName: config["model"] as? String)
        var phone: String?
        var previous: String?
        while let line = readLine() {
            guard let rpc = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
                  let method = rpc["method"] as? String, let params = rpc["params"] as? Object else { exit(23) }
            if method == "thread/start" {
                thread = UUID().uuidString
                previous = nil
                try replyThreadStart(id: rpc["id"]!, modelName: params["model"] as? String)
                continue
            }
            guard method == "turn/start",
                  params["threadId"] as? String == thread, let input = params["input"] as? [Object],
                  input.contains(where: { ($0["url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true }),
                  let prompt = input.compactMap({ $0["text"] as? String }).last,
                  let last = prompt.split(separator: "\n").last,
                  let evidence = try JSONSerialization.jsonObject(with: Data(last.utf8)) as? Object,
                  let source = evidence["sourceID"] as? String,
                  let schema = params["outputSchema"] as? Object,
                  (schema["required"] as? [String])?.contains("frameID") == true else { exit(23) }
            if let phone, phone != source { exit(24) }
            phone = source
            if source == "no-reasoning" && params["summary"] as? String != "none" { exit(26) }
            if source == "reasoning" && params["summary"] as? String != "concise" { exit(27) }
            if source == "turn-error" {
                try send(["id": rpc["id"]!, "error": ["code": -32601, "message": "Method not found"] as Object])
                return
            }
            let turn = UUID().uuidString
            let item = UUID().uuidString
            try send(["id": rpc["id"]!, "result": ["turn": ["id": turn, "status": "inProgress"]]])
            if source == "exit" { exit(25) }
            var result = answer(prompt, thread: source == "reasoning" ? thread : nil)
            result["frameID"] = evidence["frameID"]
            if source == "wrong-frame" { result["frameID"] = UUID().uuidString }
            if source == "missing-frame" { result.removeValue(forKey: "frameID") }
            let data = try JSONSerialization.data(withJSONObject: result)
            let text = source == "corrupt" ? "{" : String(decoding: data, as: UTF8.self)
            let id = source == "wrong-turn" ? "foreign" : source == "late" ? previous ?? turn : turn
            let context = ["threadId": source == "wrong-thread" ? "foreign" : thread, "turnId": id]
            func event(_ method: String, _ fields: Object) throws {
                var envelope: Object = fields
                for (key, value) in context { envelope[key] = value }
                try send(["method": method, "params": envelope])
            }
            if source == "reasoning" {
                try event("item/reasoning/summaryTextDelta", ["delta": "Inspecting "])
                try event("item/reasoning/summaryTextDelta", ["delta": "search bar"])
                try event("item/completed", ["item": ["type": "reasoning", "id": UUID().uuidString, "summary": ["Inspecting search bar"]]])
            }
            if source == "host-tool" {
                try event("item/completed", ["item": ["type": "commandExecution", "id": UUID().uuidString]])
            }
            try event("item/completed", ["item": ["type": "agentMessage", "id": UUID().uuidString,
                "phase": "commentary", "text": "Reading the screen"]])
            // Even a syntactically valid JSON object in a delta is not an acknowledgement.
            for part in [String(text.prefix(19)), String(text.dropFirst(19))] {
                try event("item/agentMessage/delta", ["itemId": item, "delta": part])
            }
            if source == "wait" { sleep(10); return }
            if source != "missing" {
                var message: Object = ["type": "agentMessage", "id": item, "text": text]
                if !["no-phase", "failed", "interrupted", "conflict"].contains(source) { message["phase"] = "final_answer" }
                try event("item/completed", ["item": message])
                if source == "conflict" {
                    message["id"] = UUID().uuidString
                    result["decision"] = ["kind": "tap", "x": 0.95, "y": 0.1, "reason": "Conflict"] as Object
                    message["text"] = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
                    try event("item/completed", ["item": message])
                }
            }
            if source == "early" { sleep(10); return }
            let status = ["failed", "interrupted"].contains(source) ? source : "completed"
            try send(["method": "turn/completed", "params": ["threadId": thread, "turn": ["id": turn, "status": status]] as Object])
            previous = turn
        }
    }

    static func fakeClaude() throws {
        let args = CommandLine.arguments
        guard args.contains("--safe-mode"), args.contains("--no-session-persistence"), args.contains("--strict-mcp-config"),
              args.contains("--disable-slash-commands"), args.contains("--no-chrome"), args.contains("dontAsk"),
              let tools = args.firstIndex(of: "--tools"), args[tools + 1].isEmpty,
              let schema = args.firstIndex(of: "--json-schema"), args[schema + 1].contains("frameID") else { exit(12) }
        usleep(100_000)
        var phone: String?
        while let line = readLine() {
            let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            let content = (request["message"] as! [String: Any])["content"] as! [[String: Any]]
            let prompt = content[0]["text"] as! String
            let evidence = try JSONSerialization.jsonObject(with: Data(prompt.split(separator: "\n").last!.utf8)) as! [String: Any]
            let source = evidence["sourceID"] as! String
            if let phone, source != phone { exit(13) }
            phone = source
            var result = answer(prompt)
            result["frameID"] = evidence["frameID"]
            switch source {
            case "wrong-frame": result["frameID"] = UUID().uuidString
            case "missing-frame": result.removeValue(forKey: "frameID")
            case "corrupt": FileHandle.standardOutput.write(Data("broken\n".utf8)); return
            case "oversize": FileHandle.standardOutput.write(Data(repeating: 65, count: 1_000_001)); return
            case "wait": sleep(10); return
            case "exit": exit(19)
            default: break
            }
            let reply = try JSONSerialization.data(withJSONObject: ["type": "result", "subtype": "success",
                "is_error": false, "structured_output": result] as [String: Any])
            FileHandle.standardOutput.write(Data("{\"type\":\"system\"}\n".utf8) + reply.prefix(47))
            usleep(1_000)
            FileHandle.standardOutput.write(reply.dropFirst(47) + Data([10]))
        }
    }
}
