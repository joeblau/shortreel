import CoreGraphics
import Foundation

/// No capture device, camera access or planner connection is required.
@main @MainActor
enum PhoneFrameSchedulingTests {
    enum Failure: Error { case unexpected(String) }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure.unexpected(message) }
    }

    private static func preview(_ seconds: Double, _ shade: UInt8 = 0, source: String = "A") -> PhoneScreenPreview {
        let context = CGContext(data: nil, width: 32, height: 64, bitsPerComponent: 8, bytesPerRow: 32,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: Double(shade) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        let image = context.makeImage()!
        return PhoneScreenPreview(capturedAt: Date(timeIntervalSinceReferenceDate: seconds),
                                  cgImage: image, sourceID: source, pixels: PhoneScreenComparison.screenFingerprint(image))
    }

    @MainActor private final class Probe {
        var frames: [UUID] = []
        var pauseFirst = false
        var paused: CheckedContinuation<Void, Never>?

        func encode(_ preview: PhoneScreenPreview) async -> PhoneScreenFrame? {
            frames.append(preview.id)
            if pauseFirst && frames.count == 1 {
                await withCheckedContinuation { paused = $0 }
            }
            return preview.encoded()
        }

        func wait(until count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while frames.count < count {
                guard ContinuousClock.now < deadline else { throw Failure.unexpected("Encoding stalled") }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    static func main() async throws {
        try await coalesces()
        try await cadence()
        try await explicitConsumers()
        try await isolation()
        try await reconnectBackoff()
        print("Frame scheduling passed (coalescing, adaptive cadence, explicit requests, reconnect, per-phone isolation)")
    }

    private static func reconnectBackoff() async throws {
        actor Delays {
            var values = [Duration]()
            func record(_ value: Duration) { values.append(value) }
        }
        let delays = Delays()
        let scheduler = DeviceReconnectScheduler { delay in await delays.record(delay) }
        var a = 0, b = 0
        for attempt in 1...5 {
            for _ in 0..<4 { scheduler.schedule("A") { a += 1 } }
            try await TransactionTestSupport.until { a >= attempt }
            try check(a == attempt, "Duplicate disconnects spent more than one reconnect attempt")
        }
        scheduler.schedule("A") { a += 1 }
        scheduler.schedule("B") { b += 1 }
        try await TransactionTestSupport.until { b == 1 }
        let expected: [Duration] = [1, 2, 4, 8, 16, 1].map { .seconds($0) }
        let observed = await delays.values
        try check(a == 5 && observed == expected, "Retry limit or per-phone backoff broke")
        scheduler.reset("A")
        scheduler.schedule("A") { a += 100 }
        scheduler.reset("A")
        scheduler.schedule("A") { a += 1 }
        try await TransactionTestSupport.until { a >= 6 }
        try check(a == 6 && b == 1, "Manual disconnect left a retry alive or reset the wrong phone")
    }

    private static func explicitConsumers() async throws {
        let probe = Probe()
        probe.pauseFirst = true
        let frames = PhoneModelFrameScheduler { await probe.encode($0) }
        frames.reset(sourceID: "A")
        let first = preview(0)
        let firstRequest = Task { await frames.frame(for: first) }
        try await probe.wait(until: 1)
        let next = preview(0.2, 96)
        frames.observe(next)
        try check(await frames.frame(for: next)?.id == next.id, "New demand waited for a different request")
        probe.paused?.resume()
        try check(await firstRequest.value?.id == first.id, "New demand cancelled another consumer")
        try check(probe.frames == [first.id, next.id], "An explicit request double-encoded a queued sample")
    }

    private static func coalesces() async throws {
        let probe = Probe()
        probe.pauseFirst = true
        let frames = PhoneModelFrameScheduler { await probe.encode($0) }
        frames.reset(sourceID: "A")
        let first = preview(0)
        frames.observe(first)
        try await probe.wait(until: 1)
        // An overloaded encoder sees the last sample, never the backlog.
        for index in 1...30 { frames.observe(preview(Double(index) / 30, 96)) }
        let last = preview(1.1, 224)
        frames.observe(last)
        frames.observe(preview(0.9, 112))
        frames.observe(preview(2, 114, source: "B"))
        probe.paused?.resume()
        try await probe.wait(until: 2)
        let frame = await frames.frame(for: last)
        try check(probe.frames == [first.id, last.id], "Stale preview or duplicate JPEG reached the encoder")
        try check(frame?.id == last.id && frame?.capturedAt == last.capturedAt && frame?.cgImage === last.cgImage,
                  "Prepared frame lost capture identity")
    }

    private static func cadence() async throws {
        let probe = Probe()
        let frames = PhoneModelFrameScheduler { await probe.encode($0) }
        let first = preview(0)
        frames.observe(preview(-1))
        frames.reset(sourceID: "A")
        frames.observe(first)
        _ = await frames.frame(for: first)
        frames.observe(preview(0.1, 224))
        frames.observe(preview(0.2, 224))
        let change = preview(0.26, 224)
        frames.observe(change)
        try await probe.wait(until: 2)
        frames.observe(preview(0.55, 200))
        let minor = preview(0.77, 200)
        frames.observe(minor)
        try await probe.wait(until: 3)
        // Static samples don't need compression, but a post-input observation
        // must still be encoded at its exact new timestamp.
        frames.observe(preview(2, 200))
        let demanded = preview(2.01, 200)
        frames.observe(demanded)
        let forced = await frames.frame(for: demanded)
        try check(forced?.id == demanded.id && forced?.capturedAt == demanded.capturedAt,
                  "An unchanged input reused an older frame")
        let immediate = preview(2.02)
        frames.observe(immediate)
        try check(await frames.frame(for: immediate)?.id == immediate.id, "Cadence delayed an explicit capture")
        try check(probe.frames == [first.id, change.id, minor.id, demanded.id, immediate.id],
                  "Preview cadence leaked into model work")
    }

    private static func isolation() async throws {
        let probe = Probe()
        probe.pauseFirst = true
        let a = PhoneModelFrameScheduler { await probe.encode($0) }
        let b = PhoneModelFrameScheduler()
        a.reset(sourceID: "A")
        b.reset(sourceID: "B")
        a.observe(preview(0))
        try await probe.wait(until: 1)
        a.observe(preview(1, 224))
        let other = preview(0, source: "B")
        b.observe(other)
        try check(await b.frame(for: other)?.id == other.id, "Busy first phone blocked the second")
        try check(await a.frame(for: other) == nil, "Scheduler accepted another phone's preview")
        a.reset()
        a.reset(sourceID: "A")
        let reconnected = preview(0.01, 40)
        a.observe(reconnected)
        _ = await a.frame(for: reconnected)
        probe.paused?.resume()
        await Task.yield()
        try check(await a.frame(for: reconnected)?.id == reconnected.id && probe.frames.count == 2,
                  "Previous stream published a stale result after reconnect")
    }
}
