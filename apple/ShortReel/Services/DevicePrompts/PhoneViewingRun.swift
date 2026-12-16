import Foundation

/// Per-request state. Only observations from the interactive loop's verified
/// route reach this value. A loading wait or a swipe earns no viewing credit.
struct PhoneViewingRun {
    enum Outcome: Equatable {
        case proceed
        case observeAgain
        case watch(Double)
        case advance(PhonePromptAction)
    }

    private struct Sample {
        let player: PhoneInteractionIndex?
        let identity: Set<String>
        let frame: PhoneScreenFrame
        let seconds: Double

        func validateNext(_ frame: PhoneScreenFrame) throws {
            guard self.frame.sourceID == frame.sourceID else { throw PhoneVisionError.sourceChanged }
            guard self.frame.id != frame.id, frame.capturedAt > self.frame.capturedAt else {
                throw PhoneVisionError.staleFrame
            }
        }
    }

    let requiresSearch: Bool
    let itemCount: Int?
    let perItem: ClosedRange<Double>?
    let totalSeconds: Double?
    private let verifyViews: Bool
    private let watchToEnd: Bool
    private let automaticAdvance: Bool
    private var playback = PhoneVideoProgressTracker()
    private var observedSeconds: Double = 0
    private(set) var searched = false
    private var querySent = false
    private var sample: Sample?
    private var advancingFrom: Sample?
    private var watched: [Set<String>] = []
    private(set) var creditedSeconds: Double = 0
    private var correction: String?
    private var misses = 0
    var count: Int { watched.count }
    private var needsSearch: Bool { requiresSearch && !searched }
    private var needsTime: Bool {
        verifyViews && (count < (itemCount ?? 1) || creditedSeconds < (totalSeconds ?? 0))
    }

    init?(goal: String,
          persona: PersonaProfile?,
          alreadySearched: Bool = false,
          currentSurface: SocialSurface? = nil) {
        let text = goal.lowercased().replacingOccurrences(of: "’", with: "'")
        func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        guard !matches(#"^\s*(?:why|what|how|describe|explain|type|write|say)\b"#) else { return nil }
        let hasContentNoun = matches(#"\b(?:videos?|clips?|reels?|shorts?|tik ?toks?|youtube|instagram|feed|content|posts?|items?)\b"#)
        let contextualPronounWatch = (currentSurface?.isVideoPlayer == true || alreadySearched)
            && matches(#"\b(?:watch|watching|view|viewing|keep watching|linger|stay)\b"#)
            && (matches(#"\b(?:it|this|one|another|for\s+\d+|to completion|to the end|all the way)\b"#)
                || matches(#"\b\d+(?:\.\d+)?\s*(?:seconds?|secs?|s|minutes?|mins?|m)\b"#))
        guard (hasContentNoun || contextualPronounWatch),
              matches(#"\b(?:find|look for|search|discover|choose|browse|watch|view|swipe through|scroll through|go through|show me|spend|pause|linger)\b"#)
        else { return nil }

        // A persona supplies the topic for discovery. It doesn't authorize
        // leaving a specified feed, watching a different clip or inventing a search.
        let stay = matches(#"\b(?:this (?:one|video|clip|reel|post|feed|page)|current (?:video|clip|reel|feed|post|screen)|already playing|for you (?:page|feed)|fyp|(?:my|the|your|following) feed|without search\w*|(?:don't|do not|never|no) search\w*)\b"#)
            || (contextualPronounWatch && !matches(#"\bsearch\b"#))
        let explicitSearch = matches(#"\bsearch\b"#)
        requiresSearch = !alreadySearched && !stay && (persona != nil || explicitSearch)
        searched = alreadySearched && !explicitSearch
        let watching = matches(#"\b(?:watch|watching|view|viewing|spend|pause|linger|stay|wait)\b"#)
            && !matches(#"\b(?:don't|do not|never) (?:watch|wait|pause)\b"#)
        let normalized = Self.numbers(text).replacingOccurrences(of: #"\b(?:a|one) (minute|second)\b"#,
                                                                   with: "1 $1", options: .regularExpression)
        let count = Self.captures(#"\b(\d+)\s+(?:(?:different|relevant|short|interesting|related|full|entire|tiktok|youtube|instagram)\s+){0,3}(?:videos?|clips?|reels?|shorts?|tiktoks?|posts?|items?)\b"#, normalized).first.flatMap(Int.init)
        let time = Self.captures(#"\b(?:(\d+(?:\.\d+)?)\s*(?:-|–|to|and)\s*)?(\d+(?:\.\d+)?)\s*(seconds?|secs?|s|minutes?|mins?|m)\b"#, normalized)
        let timing: ClosedRange<Double>?
        if watching, time.count == 3, let upper = Double(time[1]) {
            let scale = time[2].hasPrefix("m") ? 60.0 : 1.0
            let lower = Double(time[0]) ?? upper
            timing = (min(lower, upper)*scale)...(max(lower, upper)*scale)
        } else {
            timing = nil
        }
        let each = matches(#"\b(?:each|every|per (?:video|clip|reel|item|post)|on (?:a |the )?(?:video|clip|reel))\b"#)
        let total = matches(#"\b(?:total|overall|in all)\b"#) || (!each && count == nil && !stay)
        itemCount = count
        perItem = total ? nil : timing
        totalSeconds = total ? timing?.lowerBound : nil
        watchToEnd = watching && timing == nil && matches(#"\b(?:full (?:videos?|reels?|shorts?|clips?)|entire|to completion|to the end|all the way through|until .{0,20}ends?)\b"#)
        verifyViews = timing != nil || (watching && count != nil) || watchToEnd
        // Leave conditional navigation, per-item work and explicit constraints to the planner.
        automaticAdvance = !matches(#"\b(?:don't|do not|never|without|no) (?:swip\w*|scroll\w*|advanc\w*|skip\w*|mov\w*|chang\w*)\b|\b(?:if|unless|previous|backwards?|swipe down|follow|share|comment|save|bookmark|like (?:each|the|every|it|them))\b"#)
        guard requiresSearch || verifyViews else { return nil }
    }

    private static func numbers(_ text: String) -> String {
        let words = ["zero","one","two","three","four","five","six","seven","eight","nine","ten",
                     "eleven","twelve","thirteen","fourteen","fifteen","sixteen","seventeen","eighteen","nineteen","twenty"]
        return text.components(separatedBy: .whitespacesAndNewlines).map { word in
            if let number = words.firstIndex(of: word) { return String(number) }
            return ["thirty":"30", "forty":"40", "fifty":"50", "sixty":"60"][word] ?? word
        }.joined(separator: " ")
    }

    private static func captures(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return [] }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    var context: String {
        var lines = [String]()
        if needsSearch {
            lines.append(querySent
                ? "Query entered. Submit it if necessary and observe the app's searchResults before opening a result."
                : "First use in-app search. Use the requested topic, otherwise derive a short topic from this phone's persona interests. Focus the visible search field, observe appSearch, type the topic and submit. Verify searchResults before opening a relevant result. Do not settle for the existing feed.")
        } else if searched {
            lines.append("In-app search verified on this phone. Choose results relevant to the requested topic and persona.")
        }
        if needsTime {
            lines.append("Timed viewing is supported. \(progress) For a relevant playing clip use kind=view, actions=[], surface=tikTokVideo, instagramReel, youtubeShort or youtubeWatch per current UI, and video with creator, caption and progress. ShortReel handles the timer. Never credit grids, ads, loading, paused or unrelated videos.")
            if watchToEnd {
                lines.append("Read the playhead fraction on each observation until the end or a verified loop. A timer alone cannot complete this clip.")
            } else if let perItem {
                lines.append("Use \(perItem.lowerBound)...\(perItem.upperBound) seconds per clip.")
            } else {
                lines.append("Choose a suitable sample duration in seconds.")
            }
            if let sample {
                lines.append("Timer elapsed. Verify the current player using kind=view again with its CURRENT creator and caption, seconds=null. Do not swipe or finish. Checking a \(sample.seconds)s interval.")
            } else if let previous = advancingFrom {
                lines.append("Already swiped up once in \(previous.player?.appName ?? "the player"). Use view for a different clip. For a clearly unrelated clip set video.relevant=false to skip without credit. Wait briefly during a transition. Never repeat the swipe on the same clip.")
            } else if count > 0 {
                lines.append("Choose another relevant video. Advance once if the last watched item is still playing.")
            }
            if automaticAdvance { lines.append("ShortReel swipes up once after verification when more clips are due.") }
        } else if verifyViews {
            lines.append("\(progress) Viewing requirement met. Finish unless the user requested further steps.")
        }
        if let correction { lines.append(correction) }
        return lines.joined(separator: "\n")
    }

    var progress: String {
        let items = itemCount.map { "\(count) of \($0) video\($0 == 1 ? "" : "s")" } ?? "\(count) video\(count == 1 ? "" : "s")"
        if watchToEnd { return "\(items) verified to the end." }
        if let totalSeconds { return "\(items) verified, \(creditedSeconds.formatted()) of \(totalSeconds.formatted())s watched." }
        return "\(items) verified, \(creditedSeconds.formatted())s watched."
    }

    /// Only successful HID dispatch to an observed in-app search field counts.
    /// Spotlight launch queries, suggestions and taps by themselves never count.
    mutating func sent(_ input: PhonePromptAction, surface: PhoneInteractionDecision.ContentSurface?) {
        if surface == .appSearch, case .typeText(let query) = input,
           !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { querySent = true }
    }

    mutating func assess(_ result: PhoneInteractionDecision, frame: PhoneScreenFrame) throws -> Outcome {
        guard result.frameID == frame.id else { throw PhoneVisionError.staleFrame }
        if querySent && result.contentSurface == .searchResults { searched = true }
        if let previous = advancingFrom {
            try previous.validateNext(frame)
            switch result.decision {
            case .needsInput: break
            case .wait:
                _ = try retry("Waiting for the next video after one swipe.")
                return .proceed
            case .view(_, let creator, let caption):
                let identity: Set<String> = ["creator:" + creator.lowercased(), "caption:" + caption.lowercased()]
                guard previous.player == result.player,
                      !PhoneWatchChecks.sameItem(previous.identity, identity),
                      !PhoneScreenComparison.sameScreen(previous.frame.cgImage, frame.cgImage) else {
                    return try retry("I swiped up once but couldn’t verify a different video in the same player.")
                }
                advancingFrom = nil
                misses = 0
                if result.unrelatedClip, let player = result.player {
                    advancingFrom = Sample(player: player, identity: identity, frame: frame, seconds: 0)
                    return .advance(player.next)
                }
            case .action(.tap, _) where searched && result.contentSurface == .searchResults:
                // Some result sets end by returning to the grid. Permit a fresh
                // selection there. Never issue another blind swipe on the grid.
                advancingFrom = nil
            default:
                return try retry("Check the new video’s creator and caption before sending another input.")
            }
        }
        switch result.decision {
        case .finished(let message):
            if needsSearch { return try retry("The in-app search hasn’t been verified yet.") }
            if needsTime || Self.reportsIncomplete(message) { return try retry("The viewing objective is incomplete. \(progress)") }
        case .view(let seconds, let creator, let caption):
            guard !needsSearch else { return try retry("Search for the requested content before watching.") }
            guard result.contentSurface == .playingVideo, needsTime else {
                return try retry("No further timed viewing is due.")
            }
            let identity: Set<String> = ["creator:" + creator.lowercased(), "caption:" + caption.lowercased()]
            let video = PhoneScreenObservation.Video(creator: creator, caption: caption, progress: result.videoProgress,
                                                     durationSeconds: nil, playing: true)
            if let before = sample {
                try before.validateNext(frame)
                let elapsed = frame.capturedAt.timeIntervalSince(before.frame.capturedAt)
                guard !result.unrelatedClip, before.player == result.player, PhoneWatchChecks.sameItem(identity, before.identity) else {
                    sample = nil
                    playback.reset()
                    return try retry("The video changed during the timer. It wasn’t counted.")
                }
                guard elapsed >= before.seconds, !PhoneScreenComparison.sameScreen(before.frame.cgImage, frame.cgImage) else {
                    return try retry("I couldn’t verify playback after the timer.")
                }
                if watchToEnd {
                    guard let fraction = video.progress else { return try retry("I couldn’t read the video’s progress bar.") }
                    let evidence = playback.observe(video, at: frame.capturedAt)
                    if !evidence.replayCandidate && !(fraction == 1 && evidence.isAdvancing) {
                        guard evidence.isAdvancing else { return try retry("The playhead hasn’t advanced to a verified end yet.") }
                        observedSeconds += before.seconds
                        sample = Sample(player: result.player, identity: identity, frame: frame, seconds: before.seconds)
                        misses = 0
                        correction = nil
                        return .watch(before.seconds)
                    }
                }
                watched.append(before.identity)
                creditedSeconds += observedSeconds + before.seconds
                sample = nil
                playback.reset()
                misses = 0
                correction = nil
                if needsTime, automaticAdvance, let player = result.player {
                    advancingFrom = Sample(player: player, identity: identity, frame: frame, seconds: 0)
                    return .advance(player.next)
                }
                return .observeAgain
            }
            guard !result.unrelatedClip else { return try retry("Choose a relevant clip before starting the timer.") }
            guard !watched.contains(where: { PhoneWatchChecks.sameItem($0, identity) }) else {
                return try retry("That video was already counted. Choose a different one.")
            }
            let duration: Double
            observedSeconds = 0
            if watchToEnd {
                guard video.progress != nil else { return try retry("I couldn’t read the video’s progress bar.") }
                _ = playback.observe(video, at: frame.capturedAt)
                duration = min(3, seconds)
            } else if let perItem {
                duration = min(perItem.upperBound, max(perItem.lowerBound, seconds))
            } else if let totalSeconds, totalSeconds > creditedSeconds {
                duration = min(seconds, totalSeconds - creditedSeconds)
            } else { duration = seconds }
            guard duration > 0, duration <= 300 else {
                throw PhoneVisionError.unavailable("This viewing interval is outside the five-minute Agent limit.")
            }
            sample = Sample(player: result.player, identity: identity, frame: frame, seconds: duration)
            correction = nil
            return .watch(duration)
        case .needsInput(let message):
            if needsTime && Self.reportsIncomplete(message) && result.observation.state != .dialog {
                return try retry("The native viewing timer is available. \(progress)")
            }
        case .action, .wait:
            if verifyViews, !needsTime, automaticAdvance, result.contentSurface == .playingVideo,
               case .action(.swipe, _) = result.decision {
                return try retry("The requested viewing is complete. Do not advance past the last video.")
            }
            if needsSearch, result.contentSurface == .playingVideo, case .action(.swipe, _) = result.decision {
                return try retry("Open the in-app search instead of swiping through the feed.")
            }
            if sample != nil && result.contentSurface == .playingVideo {
                return try retry("Verify the playing video with kind=view before continuing.")
            }
            sample = nil
            playback.reset()
        }
        correction = nil
        misses = 0
        return .proceed
    }

    private mutating func retry(_ message: String) throws -> Outcome {
        misses += 1
        guard misses <= 2 else { throw PhoneVisionError.unavailable(message) }
        correction = message
        return .observeAgain
    }

    static func reportsIncomplete(_ message: String) -> Bool {
        message.lowercased().replacingOccurrences(of: "’", with: "'").range(
            of: #"\b(?:can(?:not|'t)|could(?: not|n't)|unable to|did(?: not|n't)|does(?: not|n't) support|couldn't reliably)\b.{0,65}\b(?:complete|finish|watch|timed viewing|viewing pauses|wait|requested task)\b"#,
            options: .regularExpression) != nil
    }
}
