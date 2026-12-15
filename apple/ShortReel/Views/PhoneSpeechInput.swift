import AVFoundation
import Observation
import Speech

/// One utterance belongs to the phone, draft and running objective selected at mic-down.
/// Partial recognition is only a preview. Only a final result is eligible for delivery.
@Observable @MainActor
final class PhoneSpeechInput {
    struct Target: Equatable {
        let device: String
        let session: ObjectIdentifier
        let run: UUID?
        let persona: PersonaProfile?
        let draft: String

        func compose(_ words: String) -> String {
            [draft, words].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    enum Phase { case idle, requesting, listening, finishing }
    enum Update: Sendable { case partial(String), final(String), failed }
    struct Recording {
        let finish: () -> Void
        let cancel: () -> Void
    }
    typealias Receiver = @MainActor @Sendable (Update) -> Void
    typealias Start = @MainActor (@escaping Receiver) async throws -> Recording

    private(set) var phase: Phase = .idle
    private(set) var preview = ""
    private(set) var target: Target?
    private(set) var ready = false
    var message: String?
    var isActive: Bool { target != nil }

    // WindowGroup can open multiple inspectors. Only one may receive the Mac's audio.
    private static weak var owner: PhoneSpeechInput?
    private let start: Start
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var recording: Recording?

    init(start: @escaping Start = PhoneSpeechInput.listen) {
        self.start = start
    }

    func begin(_ target: Target) {
        cancel()
        Self.owner?.cancel("Dictation moved to another window. Nothing was sent.")
        Self.owner = self
        self.target = target
        phase = .requesting
        let id = generation
        operation = Task { [weak self, start] in
            do {
                let recording = try await start { [weak self] update in
                    guard let self, self.generation == id else { return }
                    switch update {
                    case .partial(let words):
                        self.preview = target.compose(words)
                    case .final(let words):
                        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            self.cancel("No speech was detected. Try again.")
                            return
                        }
                        self.preview = target.compose(words)
                        self.stopRecording()
                        self.ready = true
                    case .failed:
                        self.cancel("Couldn’t finish dictation. Try again or type the instruction.")
                    }
                }
                guard let self, self.generation == id else { recording.cancel(); return }
                self.recording = recording
                self.phase = .listening
                self.limit(to: 55)
            } catch {
                guard self?.generation == id else { return }
                self?.cancel(error.localizedDescription)
            }
        }
    }

    func finish() {
        guard phase == .listening else { return }
        phase = .finishing
        limit(to: 5)
        recording?.finish()
    }

    /// Compare again at delivery, including when an active task completed during recognition.
    func take(for current: Target?) -> String? {
        guard ready else { return nil }
        guard target == current, current != nil else {
            cancel("The target changed. Nothing was sent.")
            return nil
        }
        let text = preview
        cancel()
        return text
    }

    func cancel(_ reason: String? = nil) {
        if Self.owner === self { Self.owner = nil }
        stopRecording()
        ready = false
        target = nil
        preview = ""
        message = reason
    }

    private func stopRecording() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        timeout?.cancel()
        timeout = nil
        recording?.cancel()
        recording = nil
        phase = .idle
    }

    private func limit(to seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.cancel("Dictation timed out. Nothing was sent.")
        }
    }

    private struct Unavailable: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func listen(_ receive: @escaping Receiver) async throws -> Recording {
        try Task.checkCancellation()
        let allowed = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
        try Task.checkCancellation()
        guard allowed else {
            throw Unavailable("Allow Speech Recognition for ShortReel in System Settings → Privacy & Security.")
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw Unavailable("On-device dictation is unavailable for this Mac’s language. Type the instruction instead.")
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Unavailable("Allow Microphone access for ShortReel in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Unavailable("Choose a microphone in System Settings → Sound → Input.")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = ["AssistiveTouch", "TikTok", "Spotlight", "Home Screen"]
        let sink = SpeechAudioSink(request)
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try node.installAudioTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in
                sink.append(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            node.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable buffer, _ in sink.append(buffer) }
        }
        #else
        node.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable buffer, _ in sink.append(buffer) }
        #endif
        let recognition = recognizer.recognitionTask(with: request) { @Sendable result, error in
            let update: Update
            if let result, error == nil {
                let words = result.bestTranscription.formattedString
                update = result.isFinal ? .final(words) : .partial(words)
            } else {
                update = .failed
            }
            Task { @MainActor in receive(update) }
        }
        var tapped = true
        let finish = {
            guard tapped else { return }
            tapped = false
            node.removeTap(onBus: 0)
            engine.stop()
            sink.end()
        }
        let cancel = { [recognizer] in
            finish()
            recognition.cancel()
            withExtendedLifetime(recognizer) {}
        }
        do {
            try engine.start()
        } catch {
            cancel()
            throw Unavailable("Couldn’t start the microphone. Check the selected audio input.")
        }
        return Recording(finish: finish, cancel: cancel)
    }
}

/// AVAudioEngine can deliver a last buffer on its render queue during cancellation.
/// Serialize only request writes and the end marker. Never move audio onto the UI actor.
private final class SpeechAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { request?.append(buffer) }
    }

    func end() {
        lock.withLock {
            request?.endAudio()
            request = nil
        }
    }
}
