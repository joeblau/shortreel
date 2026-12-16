import CoreGraphics
import Foundation

@main enum PhoneMotionGuardTests {
    static let start = Date(timeIntervalSinceReferenceDate: 100)
    static let button = PhonePromptAction.tap(0.125, 0.11)

    // High-contrast controls stay fixed above and below a moving striped field.
    static func image(_ phase: Int, chrome: Bool = true, fade: Bool = false,
                      overlay: Bool = false, changedButton: Bool = false) -> CGImage {
        let context = CGContext(data: nil, width: 320, height: 640, bitsPerComponent: 8, bytesPerRow: 320,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ level: Int) {
            context.setFillColor(gray: Double(level) / 255, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        fill(0, 0, 320, 640, 30)
        if chrome {
            for x in [30, 110, 190, 270] {
                fill(x, 60, 20, 30, 245)
                fill(x, 550, 20, 30, changedButton && x == 30 ? 55 : 245)
            }
        }
        for index in 0..<24 {
            let stripe = abs((index + (fade ? 0 : phase)) % 16 - 8)
            let crossFade = fade ? (index.isMultiple(of: 2) ? phase * 14 : -phase * 14) : 0
            fill(40 + index * 10, 150, 10, 340, 70 + stripe * 13 + crossFade)
        }
        if overlay { fill(80, 240, 160, 160, 255) }
        return context.makeImage()!
    }

    static func frame(_ image: CGImage) -> PhoneScreenFrame {
        .init(id: UUID(), capturedAt: start, pixelWidth: image.width, pixelHeight: image.height,
              jpegData: Data(), cgImage: image, sourceID: "fixture")
    }

    static func main() {
        let view = CGSize(width: 200, height: 200)
        let phoneSize = CGSize(width: 100, height: 200)
        func gesture(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat) -> PhonePromptAction? {
            PhonePreviewGesture.action(from: CGPoint(x: x, y: y), to: CGPoint(x: endX, y: endY), in: view, image: phoneSize)
        }
        precondition(gesture(100, 50, 101, 51) == .tap(0.5, 0.25))
        precondition(gesture(100, 150, 100, 50) == .drag(0.5, 0.75, 0.5, 0.25))
        precondition(gesture(10, 50, 101, 51) == nil && gesture(100, 50, 175, 50) == nil)
        playingVideo()
        let initial = frame(image(0))
        let now = start.addingTimeInterval(0.12)
        var watch = PhoneMotionGuard(frame: initial)
        precondition(watch.observe(sourceID: "fixture", image: initial.cgImage, capturedAt: start))
        for step in 1...3 {
            let sample = image(step)
            precondition(watch.observe(sourceID: "fixture", image: sample,
                                       capturedAt: start.addingTimeInterval(Double(step) * 0.04),
                                       pixels: PhoneScreenComparison.screenFingerprint(sample)))
        }
        let latest = image(3)
        precondition(PhoneScreenComparison.sceneChanged(PhoneScreenComparison.screenFingerprint(initial.cgImage),
                                                       PhoneScreenComparison.screenFingerprint(latest)))
        precondition(watch.hasMotion)
        precondition(watch.allows(frame: initial, action: .swipe(.up), latestAt: now, advancingVideo: true))
        precondition(!watch.allows(frame: initial, action: .swipe(.down), latestAt: now, advancingVideo: true))
        precondition(watch.allows(frame: initial, action: button, latestAt: now))
        precondition(PhoneScreenComparison.targetMatches(initial.cgImage, latest, button))
        precondition(watch.allows(frame: initial, action: .tap(0.125, 0.89), latestAt: now))
        for action: PhonePromptAction in [.tap(0.1, 0.5), .tap(0.25, 0.11), .tap(.nan, 0.11),
                                          .swipe(.up), .typeText("text"), .doubleTap(0.125, 0.11), .home] {
            precondition(!watch.allows(frame: initial, action: action, latestAt: now))
        }
        precondition(!watch.allows(frame: frame(initial.cgImage), action: button, latestAt: now))
        precondition(!watch.allows(frame: initial, action: button, latestAt: start))

        // A transient overlay invalidates even if it vanishes before dispatch.
        for invalid in [image(4, overlay: true), image(4, changedButton: true), image(11)] {
            var copy = watch
            precondition(!copy.observe(sourceID: "fixture", image: invalid, capturedAt: now.addingTimeInterval(0.04)))
            precondition(!copy.observe(sourceID: "fixture", image: latest, capturedAt: now.addingTimeInterval(0.08)))
            precondition(!copy.allows(frame: initial, action: button, latestAt: now))
            precondition(!copy.allows(frame: initial, action: .swipe(.up), latestAt: now, advancingVideo: true))
        }
        for (source, gap) in [("other", 0.04), ("fixture", -0.04), ("fixture", 0.3)] {
            var copy = watch
            precondition(!copy.observe(sourceID: source, image: latest, capturedAt: now.addingTimeInterval(gap)))
        }
        let smaller = latest.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 320))!
        var resized = watch
        precondition(!resized.observe(sourceID: "fixture", image: smaller, capturedAt: now.addingTimeInterval(0.04)))
        var single = PhoneMotionGuard(frame: initial)
        precondition(!single.observe(sourceID: "fixture", image: latest, capturedAt: now))
        for (chrome, fade) in [(false, false), (true, true)] {
            var rejected = PhoneMotionGuard(frame: frame(image(0, chrome: chrome)))
            for step in 1...3 {
                let sample = image(step, chrome: chrome, fade: fade)
                precondition(rejected.observe(sourceID: "fixture", image: sample,
                                              capturedAt: start.addingTimeInterval(Double(step) * 0.04)) == (step < 3))
            }
        }
        print("Motion guard tests passed (fixed controls, playback, cuts, fades, overlays, target, source and time).")
    }

    /// Bright and dark cuts under fixed creator text and a separate action rail.
    /// The generic watch correctly rejects a large one-frame change. Only the
    /// dedicated already-verified player check can tolerate this transition.
    static func playingVideo() {
        func player(_ level: Double, metadata: Bool = true, rail: Bool = true, sheet: Bool = false) -> CGImage {
            let context = CGContext(data: nil, width: 320, height: 640, bitsPerComponent: 8, bytesPerRow: 320,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.setFillColor(gray: level, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 640))
            context.setFillColor(gray: 1, alpha: 1)
            if metadata {
                for x in stride(from: 10, to: 163, by: 7) {
                    context.fill(CGRect(x: x, y: 105, width: 3, height: 10))
                    if x < 95 { context.fill(CGRect(x: x, y: 128, width: 3, height: 12)) }
                }
            }
            if rail {
                for y in stride(from: 136, to: 370, by: 52) {
                    context.fillEllipse(in: CGRect(x: 285, y: y, width: 19, height: 19))
                }
            }
            if sheet { context.fill(CGRect(x: 0, y: 0, width: 320, height: 355)) }
            return context.makeImage()!
        }
        let old = frame(player(0.08))
        let current = start.addingTimeInterval(0.26)
        func accepts(_ image: CGImage, time: Date? = nil, source: String = "fixture", now: Date? = nil) -> Bool {
            PhoneScreenPreview(capturedAt: time ?? current, cgImage: image, sourceID: source)
                .continuesPlayer(old, now: now ?? current)
        }
        let cut = player(0.68)
        var watch = PhoneMotionGuard(frame: old)
        precondition(!watch.observe(sourceID: "fixture", image: cut, capturedAt: current))
        precondition(accepts(cut))
        precondition(!accepts(player(0.68, metadata: false)))
        precondition(!accepts(player(0.68, rail: false)))
        precondition(!accepts(player(0.08, metadata: false)))
        precondition(!accepts(player(0.08, rail: false)))
        precondition(!accepts(player(0.68, sheet: true)))
        precondition(!accepts(cut, source: "other"))
        precondition(!accepts(cut, time: start.addingTimeInterval(-0.01)))
        precondition(!accepts(cut, now: current.addingTimeInterval(2)))
        precondition(!accepts(cut, time: current.addingTimeInterval(2), now: current.addingTimeInterval(2)))
        precondition(!accepts(cut.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 320))!))
    }
}
