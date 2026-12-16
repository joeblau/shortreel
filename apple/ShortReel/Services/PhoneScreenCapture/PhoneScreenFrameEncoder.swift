import CoreImage
import Foundation
import ImageIO

/// Render once on the capture queue. Live previews never need a compressed copy.
struct PhoneScreenPreview: Sendable {
    let id = UUID()
    let capturedAt: Date
    let cgImage: CGImage
    let sourceID: String
    // Computed once on the capture queue only while an Agent is active.
    var pixels: [UInt8]?

    func continuesPlayer(_ frame: PhoneScreenFrame, now: Date = Date()) -> Bool {
        guard sourceID == frame.sourceID, capturedAt >= frame.capturedAt,
              (-0.1...1.5).contains(now.timeIntervalSince(capturedAt)),
              (-0.1...1.5).contains(now.timeIntervalSince(frame.capturedAt)) else { return false }
        return PhoneInteractionIndex.playerContinues(frame.cgImage, cgImage)
    }

    func encoded() -> PhoneScreenFrame? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return PhoneScreenFrame(id: id, capturedAt: capturedAt, pixelWidth: cgImage.width,
                                pixelHeight: cgImage.height, jpegData: data as Data, cgImage: cgImage, sourceID: sourceID)
    }
}

/// One per phone. The USB view and input guard receive every preview even when
/// preparing a JPEG takes longer than a display frame. This only prepares local
/// evidence. Sending a frame to a provider always requires an explicit decision.
@MainActor
final class PhoneModelFrameScheduler {
    typealias Encode = @Sendable (PhoneScreenPreview) async -> PhoneScreenFrame?

    private struct Job {
        let id: UUID
        let task: Task<PhoneScreenFrame?, Never>
        var requested: Bool
    }

    private let encode: Encode
    private var sourceID: String?
    private var newest: Date?
    private var scheduledAt: Date?
    private var lastPixels: [UInt8]?
    private var job: Job?
    private var pending: PhoneScreenPreview?
    private var prepared: PhoneScreenFrame?

    init(encode: @escaping Encode = { await PhoneModelFrameScheduler.compress($0) }) {
        self.encode = encode
    }

    @concurrent private static func compress(_ preview: PhoneScreenPreview) async -> PhoneScreenFrame? {
        guard !Task.isCancelled else { return nil }
        return preview.encoded()
    }

    func reset(sourceID: String? = nil) {
        job?.task.cancel()
        job = nil
        pending = nil
        prepared = nil
        newest = nil
        scheduledAt = nil
        lastPixels = nil
        self.sourceID = sourceID
    }

    func observe(_ preview: PhoneScreenPreview) {
        guard preview.sourceID == sourceID, preview.capturedAt > (newest ?? .distantPast) else { return }
        newest = preview.capturedAt
        if job != nil {
            pending = preview
        } else {
            scheduleIfChanged(preview)
        }
    }

    private func scheduleIfChanged(_ preview: PhoneScreenPreview) {
        if let scheduledAt, let lastPixels, let pixels = preview.pixels {
            let elapsed = preview.capturedAt.timeIntervalSince(scheduledAt)
            // Prepare up to four fresh scenes/s, two smaller updates/s, and
            // no redundant JPEGs on static screens. Demand bypasses this gate.
            guard elapsed >= 0.25,
                  !PhoneScreenComparison.sameScreen(lastPixels, pixels),
                  elapsed >= 0.5 || PhoneScreenComparison.sceneChanged(lastPixels, pixels) else { return }
        }
        _ = start(preview)
    }

    /// The caller has already applied the input barrier and settling criteria.
    /// Never substitute a nearby frame, even one with identical pixels.
    func frame(for preview: PhoneScreenPreview) async -> PhoneScreenFrame? {
        guard let sourceID else { return await encode(preview) }
        guard preview.sourceID == sourceID else { return nil }
        if let prepared, prepared.id == preview.id { return prepared }
        if let job, job.id == preview.id {
            self.job?.requested = true
            return await job.task.value
        }
        // An older request may be resuming after a newer preview arrived. It
        // must not displace the latest evidence for a different observer.
        if let newest, preview.capturedAt < newest { return await encode(preview) }
        pending = nil
        newest = preview.capturedAt
        // A simultaneous explicit consumer (for example a verifier) must not
        // cancel an already requested sample. Only prefetch is expendable.
        if job?.requested == true { return await encode(preview) }
        job?.task.cancel()
        return await start(preview, requested: true).value
    }

    private func start(_ preview: PhoneScreenPreview, requested: Bool = false) -> Task<PhoneScreenFrame?, Never> {
        scheduledAt = preview.capturedAt
        lastPixels = preview.pixels
        let task = Task<PhoneScreenFrame?, Never>(priority: .userInitiated) { [weak self, encode] in
            let frame = await encode(preview)
            guard let self, !Task.isCancelled, job?.id == preview.id else { return nil }
            prepared = frame
            job = nil
            if let next = pending {
                pending = nil
                scheduleIfChanged(next)
            }
            return frame
        }
        job = Job(id: preview.id, task: task, requested: requested)
        return task
    }
}

enum PhoneScreenFrameEncoder {
    static func encode(_ image: CIImage, using context: CIContext,
                       capturedAt: Date, sourceID: String) -> PhoneScreenFrame? {
        preview(image, using: context, capturedAt: capturedAt, sourceID: sourceID)?.encoded()
    }

    static func preview(_ image: CIImage, using context: CIContext,
                        capturedAt: Date, sourceID: String) -> PhoneScreenPreview? {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width >= 1, extent.height >= 1 else { return nil }
        let scale = min(1, 1024 / max(extent.width, extent.height))
        let translated = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scaled = translated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let bounds = CGRect(x: 0, y: 0, width: max(1, floor(min(1024, scaled.extent.width))),
                            height: max(1, floor(min(1024, scaled.extent.height))))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = context.createCGImage(scaled, from: bounds, format: .RGBA8, colorSpace: colorSpace, deferred: false),
              cgImage.width > 0, cgImage.height > 0, cgImage.width <= 1024, cgImage.height <= 1024 else { return nil }
        return PhoneScreenPreview(capturedAt: capturedAt, cgImage: cgImage, sourceID: sourceID)
    }
}
