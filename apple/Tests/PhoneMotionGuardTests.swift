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
}
