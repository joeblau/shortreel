import CoreGraphics
import Foundation

/// The Mac clipboard crosses the device boundary as literal keyboard input.
/// Reject the whole value before typing. A newline could submit a form.
enum PhonePaste {
    static func isPaste(_ action: PhonePromptAction) -> Bool {
        switch action {
        case .typeText, .press(.paste): true
        default: false
        }
    }

    enum Failure: LocalizedError {
        case empty, tooLong, unsupported

        var errorDescription: String? {
            switch self {
            case .empty: "Copy some text on this Mac first."
            case .tooLong: "Copy up to \(DevicePromptPlanner.maximumTextLength) characters at a time."
            case .unsupported: "Use one line of US keyboard text, or copy the text on the phone and choose Paste from Device."
            }
        }
    }

    static func validated(_ text: String?) throws(Failure) -> String {
        guard let text, !text.isEmpty else { throw .empty }
        guard text.utf8.count <= DevicePromptPlanner.maximumTextLength else { throw .tooLong }
        guard text.utf8.allSatisfy({ (32...126).contains($0) }) else { throw .unsupported }
        guard text.contains(where: { !$0.isWhitespace }) else { throw .empty }
        return text
    }
}

enum PhonePreviewGesture {
    // A direct swipe targets the display surface, which can be playing a video.
    // Preserve the local pixel check for taps and for all planner decisions.
    static func targetMatches(_ displayed: CGImage, _ latest: CGImage, _ action: PhonePromptAction) -> Bool {
        if case .drag = action {
            return displayed.width == latest.width && displayed.height == latest.height
        }
        return PhoneScreenComparison.targetMatches(displayed, latest, action)
    }

    static func action(from start: CGPoint, to end: CGPoint, in view: CGSize, image: CGSize) -> PhonePromptAction? {
        guard min(view.width, view.height, image.width, image.height) > 0 else { return nil }
        let scale = min(view.width / image.width, view.height / image.height)
        let width = image.width * scale, height = image.height * scale
        let origin = CGPoint(x: (view.width - width) / 2, y: (view.height - height) / 2)
        func point(_ p: CGPoint) -> CGPoint? {
            let x = (p.x - origin.x) / width, y = (p.y - origin.y) / height
            guard (0...1).contains(x), (0...1).contains(y) else { return nil }
            return CGPoint(x: x, y: y)
        }
        guard let first = point(start), let last = point(end) else { return nil }
        if hypot(end.x - start.x, end.y - start.y) < 5 { return .tap(first.x, first.y) }
        return .drag(first.x, first.y, last.x, last.y)
    }
}

struct PhoneScreenFrame: Identifiable, Sendable, Equatable {
    let id: UUID
    let capturedAt: Date
    let pixelWidth: Int
    let pixelHeight: Int
    let jpegData: Data
    let cgImage: CGImage
    let sourceID: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// Small luminance samples ignore the status bar and home indicator. These
/// comparisons schedule observations and veto stale decisions, never confirm inputs.
enum PhoneScreenComparison {
    static func screenFingerprint(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 32 * 64)
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 64, bitsPerComponent: 8,
                bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 64))
        }
        return pixels
    }

    static func sceneChanged(_ before: [UInt8], _ latest: [UInt8]) -> Bool {
        guard before.count == 2048, latest.count == 2048 else { return true }
        var changed = 0
        for index in (32 * 4)..<(32 * 60) where abs(Int(before[index]) - Int(latest[index])) > 32 {
            changed += 1
        }
        return changed >= 32 * 56 / 4
    }

    /// A moved button can be much smaller than a scene change. Check the local patch too.
    static func targetMatches(_ before: CGImage, _ latest: CGImage, _ action: PhonePromptAction) -> Bool {
        guard before.width == latest.width, before.height == latest.height else { return false }
        if before === latest { return true }
        let x: Double, y: Double
        switch action {
        case .tap(let a, let b), .doubleTap(let a, let b), .longPress(let a, let b, _),
             .drag(let a, let b, _, _), .timedDrag(let a, let b, _, _, _, _, _):
            (x, y) = (a, b)
        default: return true
        }
        let span = max(6, Double(before.width) * 0.12)
        let patch = CGRect(x: x * Double(before.width) - span/2, y: y * Double(before.height) - span/2,
                           width: span, height: span).integral
        guard let a = before.cropping(to: patch), let b = latest.cropping(to: patch) else { return false }
        return !sceneChanged(screenFingerprint(a), screenFingerprint(b))
    }

    static func sameScreen(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        sameScreen(screenFingerprint(lhs), screenFingerprint(rhs))
    }

    static func sameScreen(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == 32 * 64, lhs.count == rhs.count else { return false }
        var changed = 0
        for index in (32 * 4)..<(32 * 60) {
            if abs(Int(lhs[index]) - Int(rhs[index])) > 18 { changed += 1 }
        }
        return Double(changed) / Double(32 * 56) < 0.025
    }
}

/// One watch, one source and one decision frame. Allow a tap on a fixed toolbar
/// during sustained playback. A single changed picture can never establish motion.
/// The runner still checks the route, latest capture age and full-resolution target.
struct PhoneMotionGuard {
    private let frameID: UUID
    private let sourceID: String
    private let size: CGSize
    private let baseline: [UInt8]
    private var previous: [UInt8]
    private var lastAt: Date
    private var motionStart: Date?
    private var motionEnd: Date?
    private var lastReversal: Date?
    private var samples = 0
    private var eligible: Bool
    private var invalidated = false
    private(set) var hasMotion = false

    // Leave the first and last four rows to the system, as in sceneChanged.
    // Require visible detail in both toolbar bands, not just black letterboxing.
    private static let top = 4..<11, bottom = 53..<60
    private static let maxGap: TimeInterval = 0.18

    init(frame: PhoneScreenFrame) {
        frameID = frame.id
        sourceID = frame.sourceID
        size = CGSize(width: frame.pixelWidth, height: frame.pixelHeight)
        lastAt = frame.capturedAt
        baseline = PhoneScreenComparison.screenFingerprint(frame.cgImage)
        previous = baseline
        eligible = size.height > size.width && Self.hasDetail(baseline, in: Self.top)
            && Self.hasDetail(baseline, in: Self.bottom)
    }

    private static func hasDetail(_ pixels: [UInt8], in rows: Range<Int>) -> Bool {
        var edges = 0
        for y in rows {
            for i in (y * 32 + 1)..<((y + 1) * 32) where abs(Int(pixels[i]) - Int(pixels[i - 1])) > 32 {
                edges += 1
                if edges >= 6 { return true }
            }
        }
        return false
    }

    /// False is sticky. A transient overlay or lost frame history cannot be
    /// repaired by returning to an image that resembles the original.
    mutating func observe(sourceID: String, image: CGImage, capturedAt: Date, pixels: [UInt8]? = nil) -> Bool {
        guard !invalidated, self.sourceID == sourceID,
              size == CGSize(width: image.width, height: image.height), capturedAt >= lastAt else {
            invalidated = true
            return false
        }
        let current = pixels ?? PhoneScreenComparison.screenFingerprint(image)
        guard current.count == baseline.count, capturedAt != lastAt || current == previous else {
            invalidated = true
            return false
        }
        let changed = PhoneScreenComparison.sceneChanged(baseline, current)
        if eligible {
            eligible = track(current, at: capturedAt, changed: changed)
        }
        lastAt = capturedAt
        previous = current
        if changed || hasMotion {
            guard eligible, let motionStart, let motionEnd, let lastReversal, samples >= 3,
                  motionEnd.timeIntervalSince(motionStart) >= 0.07,
                  capturedAt.timeIntervalSince(lastReversal) <= Self.maxGap,
                  capturedAt.timeIntervalSince(motionEnd) <= Self.maxGap else {
                invalidated = true
                return false
            }
            hasMotion = true
        }
        return true
    }

    private mutating func track(_ pixels: [UInt8], at date: Date, changed: Bool) -> Bool {
        guard date.timeIntervalSince(lastAt) <= Self.maxGap else { return false }
        var moving = 0, abrupt = 0, brighter = 0, darker = 0, reversed = 0
        var run = 0
        for i in (32 * 4)..<(32 * 60) {
            let delta = Int(pixels[i]) - Int(baseline[i])
            if i < 32 * Self.top.upperBound || i >= 32 * Self.bottom.lowerBound {
                guard abs(delta) <= 18 else { return false }
                continue
            }
            let step = Int(pixels[i]) - Int(previous[i])
            if abs(step) > 8 {
                moving += 1
                let prior = Int(previous[i]) - Int(baseline[i])
                if abs(prior) > 8 && prior.signum() != step.signum() { reversed += 1 }
            }
            if abs(step) > 32 {
                abrupt += 1
                run = i.isMultiple(of: 32) ? 1 : run + 1
                if run >= 6 { return false }
            } else { run = 0 }
            if delta > 32 { brighter += 1 }
            if delta < -32 { darker += 1 }
        }
        // Reject hard cuts and sheets. In a simple cross-fade even brightening
        // and darkening pixels move monotonically. Look for recent reversals too.
        guard abrupt < 64, !changed || min(brighter, darker) >= 64 else { return false }
        if reversed >= 24 { lastReversal = date }
        if moving >= 64 {
            if let motionEnd, date.timeIntervalSince(motionEnd) > Self.maxGap {
                samples = 0
                motionStart = nil
            }
            if samples == 0 { motionStart = lastAt }
            motionEnd = date
            samples += 1
        }
        return true
    }

    func allows(frame: PhoneScreenFrame, action: PhonePromptAction, latestAt: Date, advancingVideo: Bool = false) -> Bool {
        guard hasMotion, !invalidated, frame.id == frameID, frame.sourceID == sourceID,
              latestAt == lastAt else { return false }
        if advancingVideo && action == .swipe(.up) { return true }
        guard case .tap(let x, let y) = action,
              (0...1).contains(x), (0...1).contains(y) else { return false }
        let row = Int(y * 64)
        let band = Self.top.contains(row) ? Self.top : Self.bottom
        guard band.contains(row) else { return false }
        // Require a visible control close to the tap. No exception for empty
        // padding, gestures, typing or any decision about the moving content.
        let column = Int(x * 32)
        var low = UInt8.max, high = UInt8.min
        for y in (row - 1)...(row + 1) where band.contains(y) {
            for x in max(0, column - 2)...min(31, column + 2) {
                let value = baseline[y * 32 + x]
                low = min(low, value)
                high = max(high, value)
            }
        }
        return high - low > 32
    }
}

/// Wait briefly for a settled post-input frame without stalling the loop.
struct PhoneFramePacing {
    static let limit: TimeInterval = 0.20
    private let before: [UInt8]
    private var previous: [UInt8]?
    private var previousSize: CGSize?

    init(before: CGImage) {
        self.before = PhoneScreenComparison.screenFingerprint(before)
    }

    mutating func ready(_ image: CGImage, elapsed: TimeInterval, pixels: [UInt8]? = nil) -> Bool {
        guard elapsed > 0 else { return false }
        if elapsed >= Self.limit { return true }
        let current = pixels ?? PhoneScreenComparison.screenFingerprint(image)
        let size = CGSize(width: image.width, height: image.height)
        defer {
            previous = current
            previousSize = size
        }
        guard let previous, size == previousSize,
              PhoneScreenComparison.sameScreen(previous, current) else { return false }
        return elapsed >= (PhoneScreenComparison.sameScreen(before, current) ? 0.12 : 0.06)
    }
}

struct PhoneVisionStep: Identifiable, Sendable, Equatable {
    let id: UUID
    let number: Int
    let action: String
    let detail: String
    let capturedAt: Date
    var input: PhonePromptAction? = nil
    var beforeFrame: PhoneScreenFrame? = nil
    var afterFrame: PhoneScreenFrame? = nil
    var screenChanged: Bool? = nil
    var progressNote: String? = nil
    var playbackStartFrame: PhoneScreenFrame? = nil
    var playbackReviewRequested = false
    var playbackEvidence: String? = nil

    var pageState: String? = nil
    var decisionSource: String? = nil
    var accountCheck: WarmUpAccountDecision? = nil
    var failureCheck: WarmUpFailureDecision? = nil
    var expectedChange: String? = nil
    var observedEffect: String? = nil

    var executionFeedback: String {
        let command = input?.modelInputDescription ?? action
        let result = screenChanged.map { $0
            ? "Screen pixels changed; this does NOT establish that the intended action succeeded."
            : "Screen pixels did not materially change; verify the visible controls because small changes may be missed." }
            ?? "No post-action observation available."
        let timing = "Screenshot captured at \(capturedAt.ISO8601Format())."
        let review = playbackReviewRequested ? "\n" + PhoneSearchGuidance.playbackCompletionReview : ""
        let playback = playbackEvidence.map { "\n" + $0 } ?? ""
        let route = pageState.map { " Page: \($0); decision: \(decisionSource ?? "model")." } ?? ""
        let effect = expectedChange.map { " Expected visible effect: \($0). Outcome: \(observedEffect ?? "pending verification")." } ?? ""
        return "\(number). Sent input (coordinates are normalized 0...1): \(command). Result: \(result) \(timing)\(route)\(review)\(playback)\(effect)"
    }
}

struct WarmUpAccountDecision: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case matches
        case mismatch
        case signedOut = "signed-out"
        case unreadable
    }

    var outcome: Outcome
    var evidence: String
    // Optional for decoding diagnostics from older saved runs. LLM decisions do not invent confidence scores.
    var probabilities: [String: Double]? = nil
    var margin: Double? = nil
    var threshold: Double? = nil
    var promptHash: String = ""
}

struct WarmUpFailureDecision: Codable, Equatable, Sendable {
    var stepID: String
    var failureModeID: String?
    var uncertain: Bool
    var terminal: Bool
    var detection: String
    var recovery: String
    var evidence: String
    // Optional for decoding diagnostics from older saved runs. LLM decisions do not invent confidence scores.
    var probabilities: [String: Double]? = nil
    var margin: Double? = nil
    var threshold: Double? = nil
    var promptHash: String = ""
}

enum PhoneVisionDecision: Sendable, Equatable {
    case action(PhonePromptAction, reason: String)
    case wait(seconds: Double, reason: String)
    case view(seconds: Double, creator: String, caption: String)
    case finished(String)
    case needsInput(String)

    func validated() throws -> PhoneVisionDecision {
        switch self {
        case .action(let action, let reason):
            try Self.requireDescription(reason)
            switch action {
            case .openApp, .search:
                throw PhoneVisionError.invalidDecision("Choose one visible interaction at a time.")
            case .typeText(let text):
                guard text.count <= 100 else {
                    throw PhoneVisionError.invalidDecision("Type at most 100 characters in one step.")
                }
            default: break
            }
            do { try DevicePromptPlanner.validate(.init(actions: [action])) }
            catch { throw PhoneVisionError.invalidDecision(error.localizedDescription) }
        case .wait(let seconds, let reason):
            try Self.requireDescription(reason)
            guard seconds.isFinite, (0.25...3).contains(seconds) else {
                throw PhoneVisionError.invalidDecision("Wait between a quarter second and three seconds.")
            }
        case .view(let seconds, let creator, let caption):
            guard seconds.isFinite, (0.25...300).contains(seconds), creator.count <= 100, caption.count <= 300 else {
                throw PhoneVisionError.invalidDecision("Invalid video or viewing time.")
            }
            try Self.requireDescription(creator)
            try Self.requireDescription(caption)
        case .finished(let message), .needsInput(let message):
            try Self.requireDescription(message)
        }
        return self
    }

    private static func requireDescription(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 1_000 else {
            throw PhoneVisionError.invalidDecision("The model must explain its next step briefly.")
        }
    }
}

enum PhoneVisionError: LocalizedError {
    case unavailable(String)
    case invalidDecision(String)
    case staleFrame
    case sourceChanged
    case limitReached
    case sessionTimeUp

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .invalidDecision(let message): message
        case .staleFrame: "The screen and the planned action no longer matched. Try again from the current screen."
        case .sourceChanged: "The verified phone screen or input connection changed. Check the selected iPhone and start a new request."
        case .limitReached: "Stopped at the request limit. Review the phone’s screen before continuing."
        case .sessionTimeUp: "The session’s time is up. Review the phone’s screen before continuing."
        }
    }
}

struct PhoneScreenObservation: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable, CaseIterable {
        case home, homeEditing, appSwitcher, foregroundApp, spotlight, assistiveTouch, dialog, unknown
    }
    let state: State
    let appCardsVisible: Bool
    let evidence: String

    var semanticDecisions: [PhoneSemanticDecision]? = nil
    var checkEvidence: String? = nil
    var keyboardVisible: Bool? = nil
    var nextObservationSeconds: Double? = nil
    struct Video: Codable, Sendable, Equatable {
        let creator: String
        let caption: String
        let progress: Double?
        let durationSeconds: Double?
        let playing: Bool?
        var liked: Bool? = nil
        var followButtonVisible: Bool? = nil

        var isValid: Bool {
            creator.count <= 100 && caption.count <= 300 &&
            (progress.map { $0.isFinite && (0...1).contains($0) } ?? true) &&
            (durationSeconds.map { $0.isFinite && (3...21_600).contains($0) } ?? true)
        }
        var identity: Set<String> {
            guard !creator.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return ["creator:" + creator.lowercased(), "caption:" + caption.lowercased()]
        }
    }
    var video: Video? = nil

    var summary: String { "Screen classification: \(state.rawValue). App preview cards visible: \(appCardsVisible). Evidence: \(evidence)" }

    static func decode(_ text: String) throws -> Self {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let labels: [(String, State)] = [("ASSISTIVETOUCH", .assistiveTouch), ("SPOTLIGHT", .spotlight), ("HOME", .home), ("EDITING", .homeEditing),
                                         ("SWITCHER", .appSwitcher), ("APP", .foregroundApp), ("UNKNOWN", .unknown)]
        for (label, state) in labels where trimmed.uppercased().hasPrefix(label) {
            let separator = trimmed.dropFirst(label.count).first
            guard separator == nil || separator!.isWhitespace || ":;,.(-".contains(separator!) else { continue }
            guard trimmed.count <= 600 else { break }
            return .init(state: state, appCardsVisible: state == .appSwitcher, evidence: trimmed)
        }
        let value: Self = try UITarsScreenVerification.decodeJSON(text)
        guard !value.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.evidence.count <= 600,
              value.appCardsVisible == (value.state == .appSwitcher) else {
            throw PhoneVisionError.invalidDecision("The screen observation was incomplete or contradictory. No input was sent.")
        }
        return value
    }
}

struct PhoneActionReview: Decodable, Sendable {
    enum Verdict: String, Decodable, Sendable { case allow, replan, stop }
    let verdict: Verdict
    let evidence: String

    static func decode(_ text: String) throws -> Self {
        let value: Self = try UITarsScreenVerification.decodeJSON(text)
        guard !value.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.evidence.count <= 600 else {
            throw PhoneVisionError.invalidDecision("The action check did not supply evidence. No input was sent.")
        }
        return value
    }
}

enum UITarsScreenVerification {
    static func decodeJSON<Value: Decodable>(_ text: String) throws -> Value {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("```json\n"), value.hasSuffix("```") { value = String(value.dropFirst(8).dropLast(3)) }
        else if value.hasPrefix("```\n"), value.hasSuffix("```") { value = String(value.dropFirst(4).dropLast(3)) }
        guard value.utf8.count <= 4096, let decoded = try? JSONDecoder().decode(Value.self, from: Data(value.utf8)) else {
            throw PhoneVisionError.invalidDecision("UI-TARS could not verify the screen. No input was sent.")
        }
        return decoded
    }
}
