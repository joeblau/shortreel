import Foundation
import Vision

/// App-independent evidence tied to one capture. Accessibility is supplementary: it is
/// sampled separately and must never override the screenshot's geometry or visible state.
struct PhoneAppSnapshot: Sendable {
    struct Text: Codable, Sendable, Equatable {
        let text: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Accessibility: Codable, Sendable, Equatable {
        let bundleID: String
        let tree: String
    }

    let frame: PhoneScreenFrame
    var text: [Text] = []
    var accessibility: Accessibility? = nil
    var supportsDirectHome = false
    // Optional task context is kept out of captured screen evidence.
    var persona: PersonaProfile? = nil
    var viewingContext: String? = nil
    var sessionContext: String? = nil
    var sequenceContext: String? = nil
    var socialContext: String? = nil

    var evidence: String {
        struct Evidence: Encodable {
            let frameID: UUID
            let sourceID: String
            let capturedAt: Date
            let text: [Text]
            let accessibility: Accessibility?
        }
        let value = Evidence(frameID: frame.id, sourceID: frame.sourceID, capturedAt: frame.capturedAt,
                             text: text, accessibility: accessibility)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

enum PhoneAppIntrospector {
    /// Vision's synchronous work can outlive the collection deadline. Allow at
    /// most one outstanding OCR request per phone, never reuse an older result.
    @MainActor final class TextReader {
        typealias Recognize = (PhoneScreenFrame) async throws -> [PhoneSubmissionGuard.TextRegion]
        private let recognize: Recognize
        private var reading = false

        // This transcript supplements the image. Submission and account checks
        // continue to use accurate recognition independently.
        init(recognize: @escaping Recognize = { try await PhoneSubmissionGuard.recognizeText(in: $0, level: .fast) }) {
            self.recognize = recognize
        }

        func read(_ frame: PhoneScreenFrame) async -> [PhoneSubmissionGuard.TextRegion] {
            guard !reading, !Task.isCancelled else { return [] }
            reading = true
            defer { reading = false }
            return (try? await recognize(frame)) ?? []
        }
    }

    @MainActor static func inspect(_ frame: PhoneScreenFrame, client: (any PhoneRunnerServing)? = nil,
                                   reader: TextReader = TextReader()) async throws -> PhoneAppSnapshot {
        let collection = Collection(frame: frame)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                collection.continuation = continuation
                collection.tasks = [
                    Task { @MainActor in
                        let regions = await reader.read(frame)
                        guard !Task.isCancelled else { return }
                        collection.snapshot.text = textRegions(regions)
                        collection.received()
                    },
                    Task { @MainActor in
                        let tree = await accessibility(client: client)
                        guard !Task.isCancelled else { return }
                        collection.snapshot.accessibility = tree
                        collection.received()
                    },
                    Task { @MainActor in
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        collection.finish(.success(collection.snapshot))
                    }
                ]
            }
        } onCancel: {
            Task { @MainActor in collection.finish(.failure(CancellationError())) }
        }
    }

    static func textRegions(_ regions: [PhoneSubmissionGuard.TextRegion]) -> [PhoneAppSnapshot.Text] {
        // A bounded transcript is useful for tiny labels without paying for another vision call.
        // These are text regions, not a claim that every label is an actionable control.
        return regions.filter {
            $0.confidence >= 0.5 && !$0.text.isEmpty &&
            [$0.bounds.minX, $0.bounds.minY, $0.bounds.maxX, $0.bounds.maxY].allSatisfy { $0.isFinite && (0...1).contains($0) }
        }.sorted {
            $0.bounds.minY == $1.bounds.minY ? $0.bounds.minX < $1.bounds.minX : $0.bounds.minY < $1.bounds.minY
        }.prefix(80).map {
            PhoneAppSnapshot.Text(text: String($0.text.prefix(160)), x: $0.bounds.minX, y: $0.bounds.minY,
                                  width: $0.bounds.width, height: $0.bounds.height)
        }
    }

    /// Return the evidence already available at the budget, without awaiting a cancelled
    /// runner request. Late completions cannot mutate the returned value or another frame.
    @MainActor private final class Collection {
        var snapshot: PhoneAppSnapshot
        var continuation: CheckedContinuation<PhoneAppSnapshot, Error>?
        var tasks: [Task<Void, Never>] = []
        var receivedCount = 0

        init(frame: PhoneScreenFrame) { snapshot = .init(frame: frame) }

        func received() {
            receivedCount += 1
            if receivedCount == 2 { finish(.success(snapshot)) }
        }

        func finish(_ result: Result<PhoneAppSnapshot, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            tasks.forEach { $0.cancel() }
            tasks.removeAll()
            continuation.resume(with: result)
        }
    }

    static func accessibility(client: (any PhoneRunnerServing)?) async -> PhoneAppSnapshot.Accessibility? {
        guard let client else { return nil }
        do {
            let before = try await client.appState(target: .foreground)
            guard before.state == .foreground, let bundleID = before.bundleID, !bundleID.isEmpty else { return nil }
            try Task.checkCancellation()
            let tree = try await client.tree(target: .foreground, maxDepth: 8)
            try Task.checkCancellation()
            let after = try await client.appState(target: .foreground)
            // Exact identity matters: com.example.app and com.example.app.editor are different apps.
            guard after.state == .foreground, after.bundleID == bundleID, tree.target == .foreground else { return nil }
            return .init(bundleID: String(bundleID.prefix(256)), tree: String(tree.tree.prefix(8_000)))
        } catch { return nil }
    }
}
