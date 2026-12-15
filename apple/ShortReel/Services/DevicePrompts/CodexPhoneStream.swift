import Foundation
import os

/// A single ephemeral planner thread owned by one phone. The local stdio session
/// stays open between observations and can start fresh ephemeral threads across tasks
/// without paying process-spawn startup latency. It never receives access to the HID transport.
actor CodexPhoneStream {
    struct Unsupported: Error {}
    private typealias Object = [String: Any]
    private typealias Output = AsyncThrowingStream<Data, Error>
    private let directory: URL
    private let channel: PhonePlannerProcess.Channel
    private let schema: Data
    private let events: OSAllocatedUnfairLock<Events>
    private let model: String
    private var thread = ""
    private var rpcID = 0
    private var drain: Task<Void, Error>?
    private var lastFrame: UUID?

    static func open(configuration: CodexPhonePlanner.Configuration, allowHome: Bool) async throws -> CodexPhoneStream {
        let session = try CodexPhoneStream(configuration: configuration, allowHome: allowHome)
        do {
            try await session.initializeAndStartThread()
            return session
        } catch PhonePlannerProcessError.pipeFailed {
            // Older CLIs can exit before initialize. No screenshot or goal has been sent.
            throw Unsupported()
        }
    }

    private init(configuration: CodexPhonePlanner.Configuration, allowHome: Bool) throws {
        guard PhoneVisionProvider.isValidModel(configuration.model) else {
            throw PhoneVisionError.invalidDecision("Choose a valid Codex model ID.")
        }
        model = configuration.model
        schema = try PhoneInteractionDecision.schema(allowHome: allowHome, requireFrameID: true)
        let files = FileManager.default
        let cwd = files.temporaryDirectory.appendingPathComponent("shortreel-agent-\(UUID())", isDirectory: true)
        try files.createDirectory(at: cwd, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        directory = cwd
        let state = OSAllocatedUnfairLock(initialState: Events())
        events = state
        var args = ["app-server", "--stdio", "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\"",
                    "-c", "web_search=\"disabled\"", "-c", "project_doc_max_bytes=0", "-c", "mcp_servers={}",
                    "-c", "analytics.enabled=false", "-c", "history.persistence=\"none\""]
        for feature in CodexPhonePlanner.disabledFeatures {
            args += ["--disable", feature]
        }
        args += ["--enable", "skip_host_skill_discovery"]
        let environment = PhonePlannerProcess.environment(configuration.environment, executable: configuration.executable,
                                                          authenticationKeys: ["CODEX_HOME"])
        do {
            channel = try PhonePlannerProcess.prepare(executable: configuration.executable, arguments: args,
                directory: cwd, environment: environment, timeout: configuration.timeout, maximumOutputBytes: 48_000_000,
                isReply: { line in try state.withLock { try $0.receive(line) } })
        } catch {
            try? files.removeItem(at: cwd)
            throw error
        }
    }

    deinit {
        drain?.cancel()
        channel.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func line(_ object: Object) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
        data.append(10)
        return data
    }

    private func nextRPCID() -> Int {
        rpcID += 1
        return rpcID
    }

    private func initializeAndStartThread() async throws {
        let initID = nextRPCID()
        events.withLock { $0.expectRPC(initID, allowUnsupported: true) }
        let hello: Object = ["clientInfo": ["name": "shortreel", "version": "1.0"]]
        _ = try await channel.request(try Self.line(["id": initID, "method": "initialize", "params": hello]))
        try await startThread(sendInitialized: true)
    }

    /// Starts a fresh ephemeral thread on the already-running `codex app-server` process
    /// so consecutive phone tasks avoid cold process startup.
    func startNewThread() async throws {
        if let drain {
            try await withTaskCancellationHandler { try await drain.value } onCancel: { drain.cancel() }
            self.drain = nil
        }
        try Task.checkCancellation()
        try await startThread(sendInitialized: false)
    }

    private func startThread(sendInitialized: Bool) async throws {
        let instructions = PhoneInteractionDecision.instructions + """

            Each user message contains the latest screenshot. Copy frameID exactly from the trailing JSON metadata.
            """
        let params: Object = ["ephemeral": true, "model": model, "cwd": directory.path, "sandbox": "read-only",
                              "approvalPolicy": "never", "baseInstructions": instructions,
                              "config": ["model_reasoning_effort": "low", "web_search": "disabled"]]
        let startID = nextRPCID()
        events.withLock { $0.expectRPC(startID, allowUnsupported: sendInitialized) }
        var input = Data()
        if sendInitialized {
            input.append(try Self.line(["method": "initialized"]))
        }
        input.append(try Self.line(["id": startID, "method": "thread/start", "params": params]))
        let reply = try await channel.request(input)
        guard let obj = try JSONSerialization.jsonObject(with: reply.stdout) as? Object,
              let result = obj["result"] as? Object, let info = result["thread"] as? Object,
              let id = info["id"] as? String, !id.isEmpty, info["ephemeral"] as? Bool == true,
              let policy = result["sandbox"] as? Object, policy["type"] as? String == "readOnly",
              policy["networkAccess"] as? Bool != true, result["approvalPolicy"] as? String == "never" else {
            throw PhoneVisionError.unavailable("Codex could not confirm an ephemeral, read-only phone session.")
        }
        thread = id
        lastFrame = nil
    }

    func interaction(prompt: String,
                     frame: PhoneScreenFrame,
                     history: [PhoneVisionStep],
                     includeReasoning: Bool = false,
                     onReasoningDelta: (@Sendable (String) -> Void)? = nil,
                     onReasoningEnd: (@Sendable () -> Void)? = nil) async throws -> Data {
        // A complete final item may already have released the previous command.
        // Drain that turn before starting another one on the same thread.
        if let drain {
            try await withTaskCancellationHandler { try await drain.value } onCancel: { drain.cancel() }
            self.drain = nil
        }
        try Task.checkCancellation()
        guard frame.id != lastFrame else { throw PhoneVisionError.staleFrame }
        guard (1...10_000_000).contains(frame.jpegData.count),
              frame.cgImage.width == frame.pixelWidth, frame.cgImage.height == frame.pixelHeight,
              (1...8192).contains(frame.pixelWidth), (1...8192).contains(frame.pixelHeight) else {
            throw PhoneVisionError.invalidDecision("Invalid phone image.")
        }
        // Send only the single current frame; this thread retains previous turns in context.
        let content: [Object] = [
            ["type": "text", "text": prompt],
            ["type": "image", "url": "data:image/jpeg;base64," + frame.jpegData.base64EncodedString()]
        ]
        let id = nextRPCID()
        let params: Object = [
            "threadId": thread,
            "input": content,
            "effort": "low",
            "summary": includeReasoning ? "concise" : "none",
            "outputSchema": try JSONSerialization.jsonObject(with: schema)
        ]
        let input = try Self.line(["id": id, "method": "turn/start", "params": params])
        let (stream, output) = Output.makeStream(bufferingPolicy: .bufferingOldest(1))
        let threadID = thread
        let deltaHandler = includeReasoning ? onReasoningDelta : nil
        let endHandler = includeReasoning ? onReasoningEnd : nil
        events.withLock { $0.beginTurn(id, threadID, output, onDelta: deltaHandler, onEnd: endHandler) }
        let task = Task { [channel] in
            do {
                _ = try await channel.request(input)
                output.finish()
            } catch {
                output.finish(throwing: error)
                throw error
            }
        }
        drain = task
        let data = try await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            guard let value = try await iterator.next() else {
                try Task.checkCancellation()
                throw Events.invalid
            }
            return value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard data.count <= 65_536, var result = try JSONSerialization.jsonObject(with: data) as? Object,
              let echoed = result.removeValue(forKey: "frameID") as? String, UUID(uuidString: echoed) == frame.id else {
            throw PhoneVisionError.staleFrame
        }
        lastFrame = frame.id
        return try JSONSerialization.data(withJSONObject: result)
    }

    /// All messages are consumed in pipe order on the background I/O queue. Deltas are provisional.
    /// Reasoning summaries are forwarded off the main thread only when opted in.
    private struct Events {
        static var invalid: PhoneVisionError { .invalidDecision("Invalid or unexpected Codex phone event.") }
        var expected = 1
        var expectingRPC = true
        var allowUnsupported = true
        var thread = ""
        var turn: String?
        var output: Output.Continuation?
        var answer: Data?
        var released = false
        var seen = Set<String>()
        var onReasoningDelta: (@Sendable (String) -> Void)?
        var onReasoningEnd: (@Sendable () -> Void)?
        var sawReasoningDelta = false

        mutating func expectRPC(_ id: Int, allowUnsupported: Bool) {
            expected = id
            expectingRPC = true
            self.allowUnsupported = allowUnsupported
            turn = nil
            output = nil
            answer = nil
            released = false
            onReasoningDelta = nil
            onReasoningEnd = nil
            sawReasoningDelta = false
        }

        mutating func beginTurn(_ id: Int,
                                _ threadID: String,
                                _ stream: Output.Continuation,
                                onDelta: (@Sendable (String) -> Void)?,
                                onEnd: (@Sendable () -> Void)?) {
            expected = id
            expectingRPC = false
            allowUnsupported = false
            thread = threadID
            turn = nil
            output = stream
            answer = nil
            released = false
            onReasoningDelta = onDelta
            onReasoningEnd = onEnd
            sawReasoningDelta = false
        }

        mutating func receive(_ data: Data) throws -> Bool {
            guard let event = try JSONSerialization.jsonObject(with: data) as? Object else { throw Self.invalid }
            if event["id"] != nil {
                guard event["method"] == nil, event["id"] as? Int == expected else { throw Self.invalid }
                if let error = event["error"] as? Object {
                    if allowUnsupported, error["code"] as? Int == -32601 { throw Unsupported() }
                    throw PhoneVisionError.unavailable("Codex rejected the phone planner request.")
                }
                guard let result = event["result"] as? Object else { throw Self.invalid }
                if expectingRPC { return true }
                guard output != nil, turn == nil, let info = result["turn"] as? Object,
                      let id = info["id"] as? String, !id.isEmpty, seen.insert(id).inserted,
                      info["status"] as? String == "inProgress" else { throw Self.invalid }
                turn = id
                return false
            }
            guard let method = event["method"] as? String else { throw Self.invalid }
            if method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/textDelta" {
                if let params = event["params"] as? Object,
                   params["threadId"] as? String == thread,
                   let turn, params["turnId"] as? String == turn,
                   let delta = params["delta"] as? String, !delta.isEmpty {
                    sawReasoningDelta = true
                    onReasoningDelta?(delta)
                }
                return false
            }
            if method == "item/reasoning/summaryPartAdded" { return false }
            guard ["item/completed", "item/agentMessage/delta", "turn/completed"].contains(method) else { return false }
            guard let params = event["params"] as? Object, params["threadId"] as? String == thread,
                  let turn, let output else { throw Self.invalid }
            if method == "turn/completed" {
                guard let info = params["turn"] as? Object, info["id"] as? String == turn,
                      info["status"] as? String == "completed", let answer else { throw Self.invalid }
                if !released { output.yield(answer) }
                self.output = nil
                self.onReasoningDelta = nil
                self.onReasoningEnd = nil
                return true
            }
            guard params["turnId"] as? String == turn else { throw Self.invalid }
            if method == "item/agentMessage/delta" { return false }
            guard let item = params["item"] as? Object, let kind = item["type"] as? String else { throw Self.invalid }
            if kind == "reasoning" {
                if !sawReasoningDelta, let onReasoningDelta {
                    let summary = (item["summary"] as? [String])?.joined(separator: "\n")
                        ?? (item["text"] as? String)
                    if let summary, !summary.isEmpty {
                        onReasoningDelta(summary)
                    }
                }
                onReasoningEnd?()
                sawReasoningDelta = false
                return false
            }
            if ["userMessage", "contextCompaction"].contains(kind) { return false }
            guard kind == "agentMessage" else { throw Self.invalid }
            let phase = item["phase"] as? String
            if phase == "commentary" || phase == "partial_answer" { return false }
            guard phase == nil || phase == "final_answer", answer == nil, let text = item["text"] as? String,
                  !text.isEmpty, text.utf8.count <= 65_536 else { throw Self.invalid }
            let message = Data(text.utf8)
            answer = message
            if phase == "final_answer" {
                released = true
                output.yield(message)
            }
            return false
        }
    }
}
