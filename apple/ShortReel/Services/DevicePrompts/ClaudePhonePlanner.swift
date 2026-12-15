import Foundation

enum ClaudePhonePlanner {
    static let defaultModel = "sonnet"

    struct Configuration: Sendable {
        let executable: URL
        var environment: [String: String] = ProcessInfo.processInfo.environment
        var timeout: TimeInterval = 90
        var model: String = defaultModel
    }

    static var executableURL: URL? {
        findExecutable(environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func findExecutable(environment: [String: String], home: URL) -> URL? {
        if let override = environment["SHORTREEL_CLAUDE_PATH"] {
            guard override.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: override) else { return nil }
            return URL(fileURLWithPath: override)
        }
        let directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + [".local/bin", ".bun/bin", ".npm-global/bin"].map { home.appendingPathComponent($0).path }
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        return directories.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).appendingPathComponent("claude") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static var isInstalled: Bool { executableURL != nil }
    static var unavailabilityReason: String? {
        isInstalled ? nil : "Install Claude Code and run ‘claude auth login’ in Terminal to use Claude."
    }

    private static func configuration(model: String) throws -> Configuration {
        guard let executable = executableURL else {
            throw PhoneVisionError.unavailable(unavailabilityReason ?? "Claude Code is unavailable.")
        }
        return .init(executable: executable, model: model)
    }

    static func nextDecision(goal: String, frame: PhoneScreenFrame, history: [PhoneVisionStep], model: String = defaultModel) async throws -> PhoneVisionDecision {
        try await nextDecision(goal: goal, frame: frame, history: history, configuration: configuration(model: model))
    }

    static func nextDecision(goal: String, frame: PhoneScreenFrame, history: [PhoneVisionStep], configuration: Configuration) async throws -> PhoneVisionDecision {
        guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              goal.count <= DevicePromptPlanner.maximumPromptLength else {
            throw PhoneVisionError.invalidDecision("Claude needs a short phone task.")
        }
        let data = try await request(prompt: PhonePlannerContext.prompt(goal: goal, history: history), frame: frame,
            history: history, schema: PhonePlannerResponse.schema(inspectOnly: false), configuration: configuration)
        return try PhonePlannerResponse.decision(from: data, goal: goal,
            imageSize: CGSize(width: frame.pixelWidth, height: frame.pixelHeight))
    }

    static func prepareInteraction(allowHome: Bool, model: String, override: Configuration? = nil,
                                   onThinking: (@Sendable (String) -> Void)? = nil) throws -> Prepared {
        try prepare(schema: PhoneInteractionDecision.schema(allowHome: allowHome, requireFrameID: true),
            configuration: override ?? configuration(model: model),
            instructionText: PhoneInteractionDecision.instructions + """

            Each user message contains the latest screenshot. Copy frameID exactly from the trailing JSON metadata.
            """, streaming: true, onThinking: onThinking)
    }

    static func inspectScreen(frame: PhoneScreenFrame, model: String = defaultModel, question: String? = nil, questions: [PhoneTransactionQuestion] = []) async throws -> PhoneScreenObservation {
        try await inspectScreen(frame: frame, configuration: configuration(model: model), question: question, questions: questions)
    }

    static func inspectScreen(frame: PhoneScreenFrame, configuration: Configuration, question: String? = nil, questions: [PhoneTransactionQuestion] = []) async throws -> PhoneScreenObservation {
        let data = try await request(prompt: PhonePlannerContext.semanticPrompt(focus: question, questions: questions),
            frame: frame, history: [], schema: PhonePlannerResponse.schema(inspectOnly: true, questions: questions), configuration: configuration,
            instructionText: questions.isEmpty ? PhonePlannerContext.inspectionInstructions : PhonePlannerContext.semanticInstructions)
        return try PhonePlannerResponse.observation(from: data, questions: questions, frameID: frame.id)
    }

    static func arguments(instructions: URL, schema: Data, model: String) throws -> [String] {
        guard PhoneVisionProvider.isValidModel(model) else {
            throw PhoneVisionError.invalidDecision("Choose a valid Claude model ID or alias.")
        }
        return ["--print", "--model", model, "--effort", "low", "--input-format", "stream-json",
                "--output-format", "stream-json", "--verbose", "--json-schema", String(decoding: schema, as: UTF8.self),
                "--system-prompt-file", instructions.path, "--tools", "", "--safe-mode",
                "--settings", "{\"disableAllHooks\":true}", "--setting-sources", "",
                "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
                "--disable-slash-commands", "--no-chrome", "--permission-mode", "dontAsk",
                "--no-session-persistence", "--max-turns", "3"]
    }

    static func input(prompt: String, frame: PhoneScreenFrame?, history: [PhoneVisionStep]) throws -> Data {
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        let images = frame.map { PhonePlannerContext.images(frame: $0, history: history) } ?? []
        for (label, image) in images {
            guard !image.jpegData.isEmpty, image.jpegData.count <= 5_000_000,
                  (1...8192).contains(image.pixelWidth), (1...8192).contains(image.pixelHeight),
                  image.cgImage.width == image.pixelWidth, image.cgImage.height == image.pixelHeight else {
                throw PhoneVisionError.invalidDecision("Claude needs valid phone screenshots.")
            }
            content.append(["type": "text", "text": "\(label) (\(image.pixelWidth) × \(image.pixelHeight))."])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.jpegData.base64EncodedString()]])
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content], "parent_tool_use_id": NSNull()]
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        data.append(0x0A)
        return data
    }

    static func response(from output: Data) throws -> Data {
        var final: [String: Any]?
        for line in output.split(separator: 0x0A) {
            guard let value = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  value["type"] as? String == "result" else { continue }
            guard final == nil else { throw invalidResponse() }
            final = value
        }
        guard let final, final["subtype"] as? String == "success", final["is_error"] as? Bool == false,
              let structured = final["structured_output"] as? [String: Any] else { throw invalidResponse() }
        let data = try JSONSerialization.data(withJSONObject: structured)
        guard data.count <= 65_536 else { throw invalidResponse() }
        return data
    }

    private static func invalidResponse() -> PhoneVisionError {
        .invalidDecision("Claude returned no valid final phone decision. Check ‘claude auth status’ and access to the selected model; a current Claude Code CLI is required.")
    }

    static func locateInput(request prompt: String, frame: PhoneScreenFrame, model: String = defaultModel) async throws -> PhoneVisionDecision {
        let data = try await request(prompt: prompt, frame: frame, history: [],
            schema: PhonePlannerResponse.schema(inspectOnly: false), configuration: configuration(model: model),
            instructionText: PhonePlannerContext.locationInstructions)
        return try PhonePlannerResponse.decision(from: data, goal: prompt,
            imageSize: CGSize(width: frame.pixelWidth, height: frame.pixelHeight))
    }

    static func textResponse(prompt: String, instructions: String, schema: Data, model: String = defaultModel) async throws -> Data {
        try await request(prompt: prompt, frame: nil, history: [], schema: schema,
            configuration: configuration(model: model), instructionText: instructions)
    }

    private static func request(prompt: String, frame: PhoneScreenFrame?, history: [PhoneVisionStep], schema: Data,
                                configuration: Configuration, instructionText: String = PhonePlannerContext.instructions) async throws -> Data {
        let prepared = try prepare(schema: schema, configuration: configuration, instructionText: instructionText,
            streaming: false)
        return try await prepared.response(prompt: prompt, frame: frame, history: history)
    }

    private static func prepare(schema: Data, configuration: Configuration, instructionText: String,
                                streaming: Bool, onThinking: (@Sendable (String) -> Void)? = nil) throws -> Prepared {
        try Task.checkCancellation()
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("shortreel-claude-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var transferred = false
        defer { if !transferred { try? files.removeItem(at: directory) } }
        let instructions = directory.appendingPathComponent("instructions.txt")
        guard files.createFile(atPath: instructions.path, contents: Data(instructionText.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw PhoneVisionError.unavailable("Couldn’t prepare Claude’s screenshot request.")
        }
        var environment = PhonePlannerProcess.environment(configuration.environment, executable: configuration.executable,
            authenticationKeys: ["CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"])
        environment["DISABLE_AUTOUPDATER"] = "1"
        let replyCheck: (@Sendable (Data) throws -> Bool)? = streaming ? { @Sendable line in
            try Self.isResult(line, onThinking: onThinking)
        } : nil
        let channel = try PhonePlannerProcess.prepare(executable: configuration.executable,
            arguments: arguments(instructions: instructions, schema: schema, model: configuration.model), directory: directory,
            environment: environment, timeout: configuration.timeout,
            isReply: replyCheck)
        transferred = true
        return Prepared(channel: channel, directory: directory)
    }

    private static func isResult(_ line: Data, onThinking: (@Sendable (String) -> Void)? = nil) throws -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw invalidResponse()
        }
        if let onThinking, object["type"] as? String == "assistant",
           let message = object["message"] as? [String: Any],
           let content = message["content"] as? [[String: Any]] {
            for block in content where block["type"] as? String == "thinking" {
                if let thinking = block["thinking"] as? String, !thinking.isEmpty {
                    onThinking(thinking)
                }
            }
        }
        return object["type"] as? String == "result"
    }

    final class Prepared: Sendable {
        private let channel: PhonePlannerProcess.Channel
        private let directory: URL

        fileprivate init(channel: PhonePlannerProcess.Channel, directory: URL) {
            self.channel = channel
            self.directory = directory
        }

        deinit {
            channel.close()
            try? FileManager.default.removeItem(at: directory)
        }

        func response(prompt: String, frame: PhoneScreenFrame?, history: [PhoneVisionStep]) async throws -> Data {
            let result = try await channel.request(input(prompt: prompt, frame: frame, history: history))
            try Task.checkCancellation()
            guard result.exitCode == 0 else {
                throw PhoneVisionError.unavailable("Claude Code exited with status \(result.exitCode). Run ‘claude auth login’ and check access to the selected model. A current Claude Code CLI is required.")
            }
            return try ClaudePhonePlanner.response(from: result.stdout)
        }

        func interaction(prompt: String, frame: PhoneScreenFrame, history: [PhoneVisionStep]) async throws -> Data {
            let reply = try await response(prompt: prompt, frame: frame, history: history)
            guard var root = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  let id = root.removeValue(forKey: "frameID") as? String, UUID(uuidString: id) == frame.id else {
                throw PhoneVisionError.staleFrame
            }
            return try JSONSerialization.data(withJSONObject: root)
        }
    }
}
