import Foundation
import ImageIO

struct AndroidUSBDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let state: String
    let transport: String?

    static func parse(_ listing: String, confirmedUSB: Set<String> = []) -> [Self] {
        listing.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, (fields.contains(where: { $0.hasPrefix("usb:") }) || confirmedUSB.contains(fields[0])) else { return nil }
            func field(_ prefix: String) -> String? {
                fields.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            }
            let transport = field("transport_id:").flatMap(UInt64.init).map { String($0) }
            return Self(id: fields[0], name: field("model:")?.replacingOccurrences(of: "_", with: " ") ?? "Android device",
                        state: fields[1], transport: transport)
        }
    }
}

enum AndroidADB {
    static var executable: URL? {
        let env = ProcessInfo.processInfo.environment
        let roots: [String?] = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"],
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk").path]
        let paths = roots.compactMap { $0 }.map { $0 + "/platform-tools/adb" } +
            ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        return paths.first(where: FileManager.default.isExecutableFile(atPath:)).map(URL.init(fileURLWithPath:))
    }

    enum Failure: Error { case unavailable }
    static func run(_ executable: URL, _ arguments: [String], standardInput: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        let data = try await Task.detached(priority: .utility) {
            let process = Process(), output = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            if let standardInput {
                // Bounded clipboard data fits in the pipe before launching adb.
                let pipe = Pipe()
                process.standardInput = pipe
                try pipe.fileHandleForWriting.write(contentsOf: standardInput)
                try pipe.fileHandleForWriting.close()
            }
            try process.run()
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timeout)
            defer { timeout.cancel() }
            let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure.unavailable }
            return bytes
        }.value
        try Task.checkCancellation()
        return data
    }

    static func sendText(_ text: String, executable: URL, transport: String) async throws {
        let literal = try PhonePaste.validated(text)
        // Android input text interprets %s as a space. Split that sequence across
        // commands. Keep all clipboard bytes out of shell source and Mac process arguments.
        let lines = literal.replacingOccurrences(of: "%s", with: "%\ns") + "\n"
        let command = #"while IFS= read -r line; do input text "$line" || exit 1; done"#
        _ = try await run(executable, ["-t", transport, "shell", "-T", command], standardInput: Data(lines.utf8))
    }

    static func devices(_ executable: URL) async throws -> [AndroidUSBDevice] {
        let bytes = try await run(executable, ["devices", "-l"])
        let listing = String(decoding: bytes, as: UTF8.self)
        var confirmed = Set<String>()
        for line in listing.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, !fields.contains(where: { $0.hasPrefix("usb:") }),
                  let field = fields.first(where: { $0.hasPrefix("transport_id:") }),
                  let id = UInt64(field.dropFirst("transport_id:".count)) else { continue }
            if let path = try? await run(executable, ["-t", String(id), "get-devpath"]),
               String(decoding: path, as: UTF8.self).hasPrefix("usb:") {
                confirmed.insert(String(fields[0]))
            }
        }
        return AndroidUSBDevice.parse(listing, confirmedUSB: confirmed)
    }

    static func input(_ action: PhonePromptAction, width: Int, height: Int) -> [String]? {
        func coordinate(_ v: Double, _ extent: Int) -> String { String(Int((v * Double(extent - 1)).rounded())) }
        guard width > 0, height > 0 else { return nil }
        switch action {
        case .home: return ["keyevent", "KEYCODE_HOME"]
        case .press(.paste): return ["keyevent", "KEYCODE_PASTE"]
        case .tap(let x, let y) where [x,y].allSatisfy({ (0...1).contains($0) }):
            return ["tap", coordinate(x,width), coordinate(y,height)]
        case .swipe(let direction):
            let (start, end) = direction.endpoints
            return input(.drag(start.x, start.y, end.x, end.y), width: width, height: height)
        case .drag(let x, let y, let a, let b) where [x,y,a,b].allSatisfy({ (0...1).contains($0) }):
            return ["swipe", coordinate(x,width), coordinate(y,height), coordinate(a,width), coordinate(b,height), "300"]
        default: return nil
        }
    }
}

@MainActor @Observable final class AndroidScreen {
    private(set) var frame: PhoneScreenPreview?
    private(set) var busy = false
    private(set) var status = "Connecting"
    private(set) var inputError: String?
    private var lastInput = Date.distantPast
    private(set) var generation = UUID()
    var canSend: Bool { !busy && (frame?.capturedAt ?? .distantPast) > lastInput }

    func observe(_ executable: URL, transport: String) async {
        let session = UUID()
        generation = session
        inputError = nil
        frame = nil
        defer { if generation == session { frame = nil } }
        while !Task.isCancelled && session == generation {
            do {
                let capturedAt = Date()
                let data = try await AndroidADB.run(executable, ["-t", transport, "exec-out", "screencap", "-p"])
                guard session == generation, !Task.isCancelled else { return }
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw AndroidADB.Failure.unavailable }
                frame = .init(capturedAt: capturedAt, cgImage: image, sourceID: transport)
                if canSend { status = "Live · USB" }
            } catch {
                guard session == generation, !Task.isCancelled else { return }
                frame = nil
                status = "Waiting for USB screen"
            }
            do { try await Task.sleep(for: frame == nil ? .seconds(1) : .milliseconds(140)) } catch { return }
        }
    }

    @discardableResult
    func send(_ action: PhonePromptAction, executable: URL, transport: String, displayed: PhoneScreenPreview) -> Bool {
        guard canSend, let frame, displayed.capturedAt > lastInput, displayed.sourceID == transport, frame.sourceID == transport,
              (-0.1...2).contains(-displayed.capturedAt.timeIntervalSinceNow), (-0.1...2).contains(-frame.capturedAt.timeIntervalSinceNow),
              PhonePreviewGesture.targetMatches(displayed.cgImage, frame.cgImage, action) else {
            if PhonePaste.isPaste(action) { inputError = "Wait for a fresh USB screen and paste again." }
            return false
        }
        let session = generation
        inputError = nil
        busy = true
        status = PhonePaste.isPaste(action) ? "Pasting…" : "Sending input…"
        Task {
            defer { lastInput = Date(); busy = false }
            guard generation == session, self.frame?.sourceID == transport else { return }
            do {
                if case .typeText(let text) = action {
                    try await AndroidADB.sendText(text, executable: executable, transport: transport)
                } else {
                    guard let args = AndroidADB.input(action, width: frame.cgImage.width, height: frame.cgImage.height)
                    else { throw AndroidADB.Failure.unavailable }
                    _ = try await AndroidADB.run(executable, ["-t", transport, "shell", "input"] + args)
                }
                guard generation == session else { return }
                status = "Input sent"
            } catch {
                guard generation == session else { return }
                status = "USB input unavailable"
                inputError = "Check the USB connection and the text or action on the phone before trying again."
            }
        }
        return true
    }
}
