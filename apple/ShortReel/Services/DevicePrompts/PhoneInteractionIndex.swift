import CoreGraphics
import Foundation

/// A player is identified from the current iPhone image. A requested app,
/// icon, search query or earlier screen never establishes the active player.
enum PhoneInteractionIndex: String, CaseIterable, Sendable {
    case tikTok = "tikTokVideo"
    case instagram = "instagramReel"
    case youtube = "youtubeShort"

    var appName: String {
        switch self {
        case .tikTok: "TikTok"
        case .instagram: "Instagram"
        case .youtube: "YouTube"
        }
    }

    var next: PhonePromptAction { .swipe(.up) }
    var previous: PhonePromptAction { .swipe(.down) }

    var guidance: String {
        switch self {
        case .tikTok:
            "TikTok • Search via the magnifier, choose Videos or a relevant Top result. For You and Following open vertical feeds. A search result playing full screen can retain the query at the top and an Add comment bar below the creator and caption. That is still a player. Use the top back arrow to return to results."
        case .instagram:
            "Instagram • Use Explore (magnifier), search and choose a Reel from Reels or the results grid. The Reels tab opens the feed. Look for a full-height clip with creator, audio and a vertical action rail. Stories, carousels, profile grids and ordinary feed posts are different."
        case .youtube:
            "YouTube • Search via the magnifier, use the Shorts filter or shelf, then open a Short. The Shorts tab opens the feed. Look for the vertical Like/Dislike/Share rail and channel/title. A regular watch page, landscape video or thumbnail is outside Shorts."
        }
    }

    static let instructions = """
        Identify the open app and surface from the CURRENT iPhone UI. Use these surface values only for an unobstructed, playing short-form video.
        \(allCases.map { "\($0.rawValue) — \($0.guidance)" }.joined(separator: "\n"))
        In those players, next = one {"kind":"swipe","direction":"up"} through the center. Previous = one swipe down. Read the next frame for a different creator or caption before another gesture. Do not swipe the edge, timeline or action rail. On a comments sheet, keyboard, modal, ad, LIVE, paused player or results grid, first restore or open the intended player. A visible comment placeholder alone is not an open sheet.
        """

    /// Only strong combinations of player chrome qualify for local navigation.
    /// Less structured layouts are passed to the visual observer.
    static func identify(top: Set<String>, bottom: Set<String>, rail: Set<String>) -> Self? {
        if top.isSuperset(of: ["following", "for you"]), bottom.isSuperset(of: ["home", "inbox", "profile"]),
           bottom.contains("friends") || bottom.contains("shop") { return .tikTok }
        if top.contains("search"), bottom.contains(where: { $0.hasPrefix("add comment") }),
           bottom.contains(where: { $0.hasPrefix("search ·") || $0.hasPrefix("search •") }) { return .tikTok }
        if top.contains("reels"), bottom.contains(where: { $0.contains("original audio") }),
           rail.contains("share") { return .instagram }
        if top.contains("shorts"), rail.isSuperset(of: ["dislike", "share"]) { return .youtube }
        return nil
    }

    static func matchesMetadata(_ labels: [PhoneAppSnapshot.Text], creator: String, caption: String) -> Bool {
        func normalize(_ value: String) -> String {
            value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        let obstruction = ["comments", "replies", "send to", "share to", "allow", "cancel", "return", "space",
                           "sponsored", "live now", "sign in", "enter passcode"]
        guard !labels.contains(where: { obstruction.contains($0.text.lowercased()) }) else { return false }
        let metadata = labels.filter { $0.x < 0.55 && (0.55...0.93).contains($0.y) }
            .sorted { $0.y < $1.y }.map { normalize($0.text) }.joined()
        let name = normalize(creator)
        let title = normalize(caption)
        guard name.count >= 3, title.count >= 3, let match = metadata.range(of: name) else { return false }
        return metadata[match.upperBound...].contains(title.prefix(14))
    }

    /// Veto for a single next-video swipe after the current clip was identified.
    /// The movie can change in every frame. Look for stationary white glyph
    /// edges in the creator/caption area AND the separate action rail. This
    /// never identifies an app, credits viewing time or verifies a swipe.
    static func playerContinues(_ before: CGImage, _ latest: CGImage) -> Bool {
        guard before.width == latest.width, before.height == latest.height else { return false }
        if before === latest { return true }
        let still = PhoneScreenComparison.sameScreen(before, latest)
        guard before.width >= 160, before.height > before.width else { return still }

        let width = 320, height = 640
        func luminance(_ image: CGImage) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: width * height)
            let drawn = pixels.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drawn ? pixels : nil
        }
        guard let a = luminance(before), let b = luminance(latest) else { return false }

        // Edge direction matters. A different line of text at the same
        // position or an empty white sheet must not match the old caption.
        func edge(_ pixels: [UInt8], _ i: Int) -> Int {
            let value = Int(pixels[i])
            guard value >= 185 else { return 0 }
            let dark = value - 40
            var mask = 0
            if pixels[i - 2] < dark { mask |= 1 }
            if pixels[i + 2] < dark { mask |= 2 }
            if pixels[i - width * 2] < dark { mask |= 4 }
            if pixels[i + width * 2] < dark { mask |= 8 }
            return mask
        }
        func aligned(_ columns: Range<Int>, _ rows: Range<Int>, minimum: Int) -> Bool {
            var first = 0, second = 0, shared = 0
            for y in rows {
                for x in columns {
                    let index = y * width + x
                    let lhs = edge(a, index), rhs = edge(b, index)
                    if lhs != 0 { first += 1 }
                    if rhs != 0 { second += 1 }
                    if lhs & rhs != 0 { shared += 1 }
                }
            }
            // A tiny caption change can escape the whole-screen comparison.
            // Only fall back to that comparison when neither frame has detail.
            let detail = max(first, second)
            if detail < minimum { return still }
            return shared >= minimum && shared * 100 >= detail * 65
        }
        return aligned(6..<220, 460..<574, minimum: 110)
            && aligned(275..<316, 260..<515, minimum: 80)
    }
}
