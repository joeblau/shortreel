import Foundation

/// Supported social media platforms for ShortReel's action library.
enum SocialMediaPlatform: String, CaseIterable, Codable, Hashable, Sendable {
    case x
    case tikTok
    case youtube
    case instagram

    var displayName: String {
        switch self {
        case .x: "X"
        case .tikTok: "TikTok"
        case .youtube: "YouTube"
        case .instagram: "Instagram"
        }
    }

    var appName: String { displayName }

    var platformModel: Platform {
        switch self {
        case .x: .x
        case .tikTok: .tikTok
        case .youtube: .youtube
        case .instagram: .instagram
        }
    }

    init?(platform: Platform) {
        switch platform {
        case .x: self = .x
        case .tikTok: self = .tikTok
        case .youtube: self = .youtube
        case .instagram: self = .instagram
        case .threads, .facebook: return nil
        }
    }

    init?(appName: String) {
        let normalized = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "x", "twitter", "x.com": self = .x
        case "tiktok", "tik tok": self = .tikTok
        case "youtube", "yt", "youtube shorts": self = .youtube
        case "instagram", "ig", "insta", "instagram reels": self = .instagram
        default: return nil
        }
    }

    var defaultShortVideoSurface: SocialSurface? {
        switch self {
        case .tikTok: .tikTokVideo
        case .instagram: .instagramReel
        case .youtube: .youtubeShort
        case .x: nil
        }
    }

    /// Detect all social media platforms referenced in a natural-language instruction.
    static func detect(in text: String) -> [SocialMediaPlatform] {
        let lower = text.lowercased().replacingOccurrences(of: "’", with: "'")
        func matches(_ pattern: String) -> Bool {
            lower.range(of: pattern, options: .regularExpression) != nil
        }
        var found: [SocialMediaPlatform] = []
        // Match explicit X / Twitter references without matching algebraic "2x" or coordinates.
        if matches(#"(?:^|[\s,;.(])(?:twitter|x\.com|tweets?|retweets?|quote[- ]?tweet)\b"#)
            || matches(#"\b(?:on|in|open|launch|switch to|use|go to|inside)\s+x(?:\s|$|[,.!?;])"#)
            || matches(#"(?i)^\s*x\s+(?:feed|timeline|posts?|app|search)\b"#) {
            found.append(.x)
        }
        if matches(#"\b(?:tik ?toks?|fyp|for you page)\b"#) {
            found.append(.tikTok)
        }
        if matches(#"\b(?:youtube|yt|shorts?)\b"#) {
            found.append(.youtube)
        }
        if matches(#"\b(?:instagram|insta|ig|reels?)\b"#)
            || matches(#"\b(?:instagram\s+)?stor(?:y|ies)\b"#) {
            found.append(.instagram)
        }
        return found
    }
}

/// Recognized social media surfaces across X, TikTok, YouTube, and Instagram.
enum SocialSurface: String, CaseIterable, Codable, Hashable, Sendable {
    case tikTokVideo
    case instagramReel
    case youtubeShort
    case xFeed
    case xPost
    case instagramFeed
    case instagramStory
    case youtubeWatch
    case commentsSheet
    case profilePage
    case directMessages
    case composer

    /// Surfaces beyond `PhoneInteractionIndex` that extend `PhoneInteractionDecision`'s surface enum.
    static let additionalSurfaces: [SocialSurface] = [
        .xFeed, .xPost, .instagramFeed, .instagramStory, .youtubeWatch,
        .commentsSheet, .profilePage, .directMessages, .composer
    ]

    var platform: SocialMediaPlatform? {
        switch self {
        case .tikTokVideo: .tikTok
        case .instagramReel, .instagramFeed, .instagramStory: .instagram
        case .youtubeShort, .youtubeWatch: .youtube
        case .xFeed, .xPost: .x
        case .commentsSheet, .profilePage, .directMessages, .composer: nil
        }
    }

    var shortVideoPlayer: PhoneInteractionIndex? {
        switch self {
        case .tikTokVideo: .tikTok
        case .instagramReel: .instagram
        case .youtubeShort: .youtube
        default: nil
        }
    }

    var isShortVideoPlayer: Bool { shortVideoPlayer != nil }

    var isVideoPlayer: Bool {
        switch self {
        case .tikTokVideo, .instagramReel, .youtubeShort, .youtubeWatch: true
        default: false
        }
    }

    var displayName: String {
        switch self {
        case .tikTokVideo: "TikTok video"
        case .instagramReel: "Instagram Reel"
        case .youtubeShort: "YouTube Short"
        case .xFeed: "X feed"
        case .xPost: "X post"
        case .instagramFeed: "Instagram feed"
        case .instagramStory: "Instagram Story"
        case .youtubeWatch: "YouTube video"
        case .commentsSheet: "Comments"
        case .profilePage: "Profile"
        case .directMessages: "Direct Messages"
        case .composer: "Composer"
        }
    }

    /// Lightweight OCR surface hint across all four platforms. Never overrides screenshot grounding.
    static func identify(labels: [PhoneAppSnapshot.Text]) -> (surface: SocialSurface, platform: SocialMediaPlatform?)? {
        let valid = labels.filter { $0.width > 0 && $0.height > 0 && $0.x >= 0 && $0.y >= 0 }
        guard !valid.isEmpty else { return nil }
        func norm(_ item: PhoneAppSnapshot.Text) -> String {
            item.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "’", with: "'")
        }
        let all = Set(valid.map(norm))
        let top = Set(valid.filter { $0.y < 0.2 }.map(norm))
        let bottom = Set(valid.filter { $0.y > 0.85 }.map(norm))
        let rail = Set(valid.filter { $0.x > 0.72 && (0.2...0.92).contains($0.y) }.map(norm))

        if all.contains("comments") || all.contains("replies") || bottom.contains(where: { $0.hasPrefix("post your reply") }) {
            let platform: SocialMediaPlatform? = all.contains("post your reply") ? .x : nil
            return (.commentsSheet, platform)
        }
        if let player = PhoneInteractionIndex.identify(top: top, bottom: bottom, rail: rail),
           let surface = SocialSurface(rawValue: player.rawValue) {
            return (surface, surface.platform)
        }
        // X post detail vs X timeline feed.
        if all.contains("post") && top.contains("post") && all.contains(where: { $0.hasPrefix("post your reply") || $0.contains("reposts") || $0.contains("quotes") }) {
            return (.xPost, .x)
        }
        if top.isSuperset(of: ["for you", "following"]) && !bottom.contains("friends") && !bottom.contains("inbox")
            && valid.contains(where: { $0.text.contains("@") && (0.12...0.85).contains($0.y) }) {
            return (.xFeed, .x)
        }
        // Instagram Home feed & Story.
        if top.contains("instagram") && all.contains(where: { $0.contains("liked by") || $0.hasPrefix("view all") }) {
            return (.instagramFeed, .instagram)
        }
        if bottom.contains(where: { $0.hasPrefix("send message") }) && top.contains(where: { $0.hasSuffix("h") || $0.hasSuffix("m") }) {
            return (.instagramStory, .instagram)
        }
        // YouTube standard watch page.
        if all.contains("subscribe") && all.contains("comments") && all.contains("share") && !top.contains("shorts") {
            return (.youtubeWatch, .youtube)
        }
        // Profile surfaces across platforms.
        if all.contains("followers") && all.contains("following") {
            let platform: SocialMediaPlatform? = if all.contains("edit profile") && all.contains("share profile") {
                .instagram
            } else if bottom.contains("profile") && all.contains("likes") {
                .tikTok
            } else if all.contains("posts") && all.contains("replies") && all.contains("media") {
                .x
            } else {
                nil
            }
            return (.profilePage, platform)
        }
        if all.contains("subscribers") && all.contains("videos") && (all.contains("shorts") || all.contains("subscribe")) {
            return (.profilePage, .youtube)
        }
        return nil
    }
}

/// Canonical catalog of actions possible across X, TikTok, YouTube, and Instagram.
enum SocialActionKind: String, CaseIterable, Codable, Hashable, Sendable {
    enum Safety: String, Codable, Sendable {
        /// Pure observation or navigation; safe to perform and re-verify.
        case readOnly
        /// Toggles persistent account state (like, follow, save, repost); verify current state first and never retap blindly.
        case toggleEngagement
        /// Publishes or transmits content (comment, reply, quote, post, DM, send share); execute ONLY when explicitly requested.
        case sideEffect
    }

    // Navigation & feeds
    case openApp
    case openFeed
    case refreshFeed
    case nextItem
    case previousItem
    case scrollFeed
    case openItem
    case openProfile
    case openNotifications
    case goBack

    // Discovery & search
    case search
    case filterSearch
    case openTrending

    // Media consumption & playback
    case watch
    case pausePlayback
    case resumePlayback
    case toggleMute
    case expandCaption
    case viewStory

    // Engagement
    case like
    case unlike
    case dislike
    case follow
    case unfollow
    case save
    case unsave
    case repost
    case quote
    case share
    case notInterested

    // Comments & messaging
    case openComments
    case scrollComments
    case closeComments
    case comment
    case likeComment
    case directMessage

    // Creation
    case createPost

    var safety: Safety {
        switch self {
        case .openApp, .openFeed, .refreshFeed, .nextItem, .previousItem, .scrollFeed,
             .openItem, .openProfile, .openNotifications, .goBack, .search, .filterSearch,
             .openTrending, .watch, .pausePlayback, .resumePlayback, .toggleMute,
             .expandCaption, .viewStory, .openComments, .scrollComments, .closeComments:
            .readOnly
        case .like, .unlike, .dislike, .follow, .unfollow, .save, .unsave, .repost, .notInterested:
            .toggleEngagement
        case .quote, .share, .comment, .likeComment, .directMessage, .createPost:
            .sideEffect
        }
    }

    /// Whether performing this action should be recorded against the active content item/creator
    /// so sequential steps never double-toggle or repeat engagement.
    var tracksPerItemEngagement: Bool {
        switch self {
        case .like, .unlike, .dislike, .follow, .unfollow, .save, .unsave, .repost, .comment, .notInterested:
            true
        default:
            false
        }
    }

    var displayName: String {
        switch self {
        case .openApp: "Open app"
        case .openFeed: "Open feed"
        case .refreshFeed: "Refresh feed"
        case .nextItem: "Next item"
        case .previousItem: "Previous item"
        case .scrollFeed: "Scroll feed"
        case .openItem: "Open item"
        case .openProfile: "Open profile"
        case .openNotifications: "Open notifications"
        case .goBack: "Go back"
        case .search: "Search"
        case .filterSearch: "Filter search"
        case .openTrending: "Open trending"
        case .watch: "Watch / read"
        case .pausePlayback: "Pause"
        case .resumePlayback: "Resume"
        case .toggleMute: "Mute / unmute"
        case .expandCaption: "Expand caption"
        case .viewStory: "View story"
        case .like: "Like"
        case .unlike: "Unlike"
        case .dislike: "Dislike"
        case .follow: "Follow / Subscribe"
        case .unfollow: "Unfollow / Unsubscribe"
        case .save: "Save / Bookmark"
        case .unsave: "Remove bookmark"
        case .repost: "Repost"
        case .quote: "Quote post"
        case .share: "Share"
        case .notInterested: "Not interested"
        case .openComments: "Open comments"
        case .scrollComments: "Scroll comments"
        case .closeComments: "Close comments"
        case .comment: "Comment / Reply"
        case .likeComment: "Like comment"
        case .directMessage: "Direct message"
        case .createPost: "Create post"
        }
    }

    var interactionKind: InteractionKind? {
        switch self {
        case .scrollFeed, .nextItem, .previousItem, .refreshFeed, .watch: .scrollFeed
        case .like, .likeComment: .like
        case .comment, .quote, .createPost: .comment
        case .follow: .follow
        case .viewStory: .viewStory
        case .save: .savePost
        case .search, .filterSearch, .openTrending: .search
        default: nil
        }
    }
}

/// Platform-specific execution specification for one social media action.
struct SocialActionSpec: Sendable, Equatable {
    let platform: SocialMediaPlatform
    let kind: SocialActionKind
    let label: String
    let supportedSurfaces: [SocialSurface]
    let controlHint: String
    let precondition: String
    let verification: String
    let localGesture: PhonePromptAction?

    var safety: SocialActionKind.Safety { kind.safety }

    var promptLine: String {
        "[\(platform.displayName) · \(label)] \(controlHint) Check first: \(precondition) Verify: \(verification)"
    }
}

/// Comprehensive library of social media actions for X, TikTok, YouTube, and Instagram,
/// applied dynamically during interactive phone runs and sequential plans.
enum SocialActionLibrary {
    struct Analysis: Sendable, Equatable {
        let platforms: [SocialMediaPlatform]
        let actions: [SocialActionKind]
        let specs: [SocialActionSpec]
        let unsupported: [(platform: SocialMediaPlatform, action: SocialActionKind)]

        var isEmpty: Bool { actions.isEmpty && specs.isEmpty }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.platforms == rhs.platforms && lhs.actions == rhs.actions && lhs.specs == rhs.specs
                && lhs.unsupported.map { "\($0.platform.rawValue):\($0.action.rawValue)" }
                == rhs.unsupported.map { "\($0.platform.rawValue):\($0.action.rawValue)" }
        }
    }

    /// Compact cross-platform overview included in planner system instructions so all four
    /// social networks are first-class citizens from turn 1.
    static let compactOverview = """
        Social media apps & surfaces (identify from the CURRENT screenshot):
        - TikTok (tikTokVideo): Right rail has creator avatar (+ follow badge), Heart (like), Comment bubble, Bookmark ribbon (save), Share/Repost arrow. Top has Following/For You & Search magnifier; bottom has Home/Friends/+/Inbox/Profile.
        - Instagram (instagramReel, instagramFeed, instagramStory): Reels right rail has Heart (like), Comment bubble, Repost arrows, Share paper-plane, Bookmark ribbon (save), ... menu; Follow pill beside username bottom-left; Add comment bar below. Home feed has Stories bar at top and heart/comment/repost/share/bookmark under each post. Explore magnifier searches For you/Reels/Accounts/Tags.
        - YouTube (youtubeShort, youtubeWatch): Shorts right rail has Thumbs-up (like), Thumbs-down (dislike), Comment bubble, Share arrow; Subscribe pill beside channel bottom-left. Standard watch page (youtubeWatch) has video top, title, Subscribe, Like/Dislike, Share, Save, and Comments card below. Search magnifier supports All/Shorts/Videos filter chips.
        - X (xFeed, xPost): Timeline (xFeed) has For you/Following tabs, top-left profile avatar (side menu), bottom Search magnifier (Top/Latest/People/Media), floating + compose button. Under each post: Reply bubble, Repost arrows (opens Repost/Quote menu), Heart (like), Bookmark ribbon, Share. Tap a post to open xPost thread/replies.
        - Shared social surfaces: commentsSheet (open comments/replies drawer), profilePage (creator/channel/account profile), directMessages (Inbox/DMs), composer (post/reply/upload editor).
        - Engagement rules: Before tapping any toggle (like, follow/subscribe, save/bookmark, repost, dislike), check its visual state on the CURRENT frame so you never undo an already-active state. Execute explicit user requests (including like, follow, save, repost, comment, reply, share, post, DM) completely and verify the visible state change on the next screenshot; use needsInput only for UNREQUESTED publishing/messaging/deletion or real blockers (login/passcode/CAPTCHA).
        """

    /// Look up the concrete action specification for a given platform and action kind.
    /// Returns `nil` if the platform does not support that action (e.g. Dislike on Instagram, Story on YouTube).
    static func spec(platform: SocialMediaPlatform, kind: SocialActionKind) -> SocialActionSpec? {
        switch platform {
        case .tikTok: tikTokSpec(kind)
        case .instagram: instagramSpec(kind)
        case .youtube: youtubeSpec(kind)
        case .x: xSpec(kind)
        }
    }

    /// All supported actions for a given platform in canonical order.
    static func supportedActions(for platform: SocialMediaPlatform) -> [SocialActionSpec] {
        SocialActionKind.allCases.compactMap { spec(platform: platform, kind: $0) }
    }

    /// All supported actions across all four platforms (X, TikTok, YouTube, Instagram).
    static func allSpecs() -> [SocialActionSpec] {
        SocialMediaPlatform.allCases.flatMap { supportedActions(for: $0) }
    }

    /// Analyze a goal/step together with known session platform/surface context to select
    /// the exact social media action specifications to apply during interaction.
    static func analyze(goal: String,
                        activePlatform: SocialMediaPlatform? = nil,
                        activeSurface: SocialSurface? = nil) -> Analysis {
        var platforms = SocialMediaPlatform.detect(in: goal)
        if platforms.isEmpty, let inferred = activeSurface?.platform ?? activePlatform {
            platforms = [inferred]
        }
        let actions = detectActions(in: goal)
        var specs: [SocialActionSpec] = []
        var unsupported: [(platform: SocialMediaPlatform, action: SocialActionKind)] = []
        for platform in platforms {
            for action in actions {
                if let resolved = spec(platform: platform, kind: action) {
                    specs.append(resolved)
                } else {
                    unsupported.append((platform, action))
                }
            }
        }
        return Analysis(platforms: platforms, actions: actions, specs: specs, unsupported: unsupported)
    }

    /// Build concise, actionable guidance injected into the planner prompt for the active step.
    static func promptGuidance(for analysis: Analysis,
                               activeSurface: SocialSurface? = nil,
                               performedOnCurrentItem: Set<SocialActionKind> = []) -> String? {
        guard !analysis.specs.isEmpty || !analysis.unsupported.isEmpty || !performedOnCurrentItem.isEmpty else {
            return nil
        }
        var lines: [String] = []
        if !analysis.specs.isEmpty {
            lines.append("Social action specs for this step:")
            for item in analysis.specs.prefix(6) {
                lines.append("- " + item.promptLine)
            }
        }
        if !analysis.unsupported.isEmpty {
            let notes = analysis.unsupported.map { "\($0.action.displayName) is not supported on \($0.platform.displayName)" }
            lines.append("Platform limits: " + notes.joined(separator: "; ") + ".")
        }
        if !performedOnCurrentItem.isEmpty {
            let done = performedOnCurrentItem.map(\.rawValue).sorted().joined(separator: ", ")
            lines.append("Already verified on current item in this session: \(done). Do not toggle off or repeat unless explicitly asked to undo.")
        }
        if let activeSurface {
            lines.append("Last observed surface: \(activeSurface.rawValue) (confirm against CURRENT screenshot).")
        }
        return lines.joined(separator: "\n")
    }

    /// Deterministic gesture fast-path when the user asks for a direct, unambiguous navigation gesture
    /// on a verified surface (e.g., next/previous short video, refresh feed, scroll comments).
    static func deterministicAction(for kind: SocialActionKind, on surface: SocialSurface) -> PhonePromptAction? {
        switch (kind, surface) {
        case (.nextItem, .tikTokVideo), (.nextItem, .instagramReel), (.nextItem, .youtubeShort):
            return .swipe(.up)
        case (.previousItem, .tikTokVideo), (.previousItem, .instagramReel), (.previousItem, .youtubeShort):
            return .swipe(.down)
        case (.nextItem, .instagramStory):
            return .tap(0.84, 0.5)
        case (.previousItem, .instagramStory):
            return .tap(0.16, 0.5)
        case (.scrollFeed, .xFeed), (.scrollFeed, .xPost), (.scrollFeed, .instagramFeed), (.scrollFeed, .youtubeWatch):
            return .swipe(.up)
        case (.scrollComments, .commentsSheet):
            return .timedDrag(0.5, 0.78, 0.5, 0.36, duration: 0.28, pressDuration: 0, holdDuration: 0)
        case (.refreshFeed, .xFeed), (.refreshFeed, .instagramFeed), (.refreshFeed, .tikTokVideo):
            return .timedDrag(0.5, 0.28, 0.5, 0.78, duration: 0.35, pressDuration: 0, holdDuration: 0)
        default:
            return nil
        }
    }

    /// Match natural-language social actions while skipping negated clauses ("don't like", "without following").
    static func detectActions(in text: String) -> [SocialActionKind] {
        // Remove quoted strings so literal text like `comment "don't forget to like"` doesn't trigger extra actions.
        let stripped = stripQuotedText(text)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
        func matches(_ pattern: String) -> Bool {
            stripped.range(of: pattern, options: .regularExpression) != nil
        }
        func negated(_ verbPattern: String) -> Bool {
            matches(#"\b(?:don't|do not|never|without|no|avoid|skip)\s+(?:the\s+)?(?:"# + verbPattern + #")\b"#)
        }

        var actions: [SocialActionKind] = []
        func add(_ kind: SocialActionKind) {
            if !actions.contains(kind) { actions.append(kind) }
        }

        if matches(#"\b(?:open|launch|switch to|go to)\s+(?:the\s+)?(?:x|twitter|tik ?tok|youtube|instagram|ig)\b"#) {
            add(.openApp)
        }
        if matches(#"\b(?:for you|following|reels tab|shorts tab|subscriptions|home feed|home tab|explore tab)\b"#) {
            add(.openFeed)
        }
        if matches(#"\b(?:refresh|pull to refresh|reload)\s+(?:the\s+)?(?:feed|timeline|page|home)\b"#) || matches(#"^\s*refresh\b"#) {
            add(.refreshFeed)
        }
        if matches(#"\b(?:search|look up|find|query)\b"#) && !negated("search(?:ing)?") {
            if matches(#"\b(?:search|look up)\b"#) || matches(#"\bfind\s+(?:a|an|some|the|\d+|videos?|reels?|shorts?|posts?|tweets?|accounts?|channels?|creators?)"#) {
                add(.search)
            }
        }
        if matches(#"\b(?:filter|switch to|tap the|select the)\s+(?:top|latest|videos?|reels?|shorts?|people|accounts?|media|audio|tags?|users?)\s*(?:tab|filter|chip)?\b"#) {
            add(.filterSearch)
        }
        if matches(#"\b(?:trending|explore page|hashtag|sound page|audio page)\b"#) {
            add(.openTrending)
        }
        if matches(#"\b(?:watch|view|spend|linger|play through|read (?:this|the) (?:post|thread|tweet))\b"#)
            && !negated("watch(?:ing)?|wait(?:ing)?") {
            add(.watch)
        }
        if matches(#"\b(?:next|skip)\s+(?:video|clip|reel|short|tik ?tok|story|post|one)\b"#) || matches(#"^\s*next\s*$"#) {
            add(.nextItem)
        }
        if matches(#"\b(?:previous|prev|last|prior)\s+(?:video|clip|reel|short|tik ?tok|story|post|one)\b"#)
            || matches(#"\bgo back one (?:video|reel|short|story)\b"#) {
            add(.previousItem)
        }
        if matches(#"\b(?:scroll|browse|swipe through|scroll through)\s+(?:the\s+)?(?:feed|timeline|posts?|home|results|page|down|up)\b"#) {
            add(.scrollFeed)
        }
        if matches(#"\b(?:open|tap|click|select|play)\s+(?:the\s+)?(?:first|second|third|top|next|this|that|a|an|one)?\s*(?:relevant\s+)?(?:video|reel|short|post|tweet|thread|result|item)\b"#) {
            add(.openItem)
        }
        if matches(#"\b(?:pause)\b"#) && !negated("pause") {
            add(.pausePlayback)
        }
        if matches(#"\b(?:resume|unpause|continue playing|press play)\b"#) {
            add(.resumePlayback)
        }
        if matches(#"\b(?:mute|unmute|toggle (?:sound|audio|mute))\b"#) {
            add(.toggleMute)
        }
        if matches(#"\b(?:expand|read more|show more|full)\s+(?:the\s+)?(?:caption|description|text)\b"#) {
            add(.expandCaption)
        }
        if matches(#"\b(?:view|watch|open)\s+(?:a|the|their|this)?\s*stor(?:y|ies)\b"#) {
            add(.viewStory)
        }

        // Engagement (check unlike/unfollow/unsave BEFORE like/follow/save)
        if matches(#"\b(?:unlike|un-like|remove (?:the |my )?like)\b"#) {
            add(.unlike)
        } else if matches(#"\b(?:like|heart|thumbs[- ]?up|upvote|double[- ]?tap to like)\b"#)
            && !matches(#"\blike\s+(?:a|an|this|that|to|how|what|when|if|you|me|something)\b"#)
            && !matches(#"\b(?:would|i'd|feel|look|looks|seems|something)\s+like\b"#)
            && !matches(#"\blike\s+(?:the\s+)?comment\b"#)
            && !negated("lik(?:e|ing)|heart(?:ing)?") {
            add(.like)
        }
        if matches(#"\b(?:dislike|thumbs[- ]?down)\b"#) && !negated("dislik(?:e|ing)") {
            add(.dislike)
        }
        if matches(#"\b(?:unfollow|unsubscribe)\b"#) {
            add(.unfollow)
        } else if matches(#"\b(?:follow|subscribe)\b"#)
            && !matches(#"\bfollowing\s+(?:tab|feed|page|list)\b"#)
            && !matches(#"\bfollow[- ]?up\b"#)
            && !negated("follow(?:ing)?|subscrib(?:e|ing)") {
            add(.follow)
        }
        if matches(#"\b(?:unsave|unbookmark|remove (?:from )?(?:saved|bookmarks?))\b"#) {
            add(.unsave)
        } else if matches(#"\b(?:bookmark|save (?:this|the|it|post|video|reel|short|to watch later|to playlist)|add to (?:bookmarks?|saved|favorites?|watch later))\b"#)
            && !negated("sav(?:e|ing)|bookmark(?:ing)?") {
            add(.save)
        }
        if matches(#"\b(?:quote[- ]?(?:tweet|post|repost|it|this))\b"#) && !negated("quot(?:e|ing)") {
            add(.quote)
        } else if matches(#"\b(?:repost|retweet|rt\b)\b"#) && !negated("repost(?:ing)?|retweet(?:ing)?") {
            add(.repost)
        }
        if matches(#"\b(?:share|copy (?:the )?link|send (?:this |the )?(?:video|reel|short|post|link))\b"#) && !negated("shar(?:e|ing)") {
            add(.share)
        }
        if matches(#"\b(?:not interested|show less|hide this|see fewer)\b"#) {
            add(.notInterested)
        }

        // Comments, replies & messaging
        if matches(#"\b(?:close|dismiss|exit|hide)\s+(?:the\s+)?(?:comments?|replies)\b"#) {
            add(.closeComments)
        }
        if matches(#"\b(?:scroll|browse|read more)\s+(?:through\s+)?(?:inside\s+)?(?:the\s+)?(?:comments?|replies)\b"#) {
            add(.scrollComments)
        }
        if matches(#"\b(?:like|heart)\s+(?:the\s+|a\s+|first\s+|top\s+)?comment\b"#) {
            add(.likeComment)
        }
        if matches(#"\b(?:leave|write|post|add|type|send|drop)\s+(?:a\s+|the\s+)?(?:comment|reply)\b"#)
            || matches(#"\b(?:comment|reply)\s+(?:on|to|saying|with|:|\")"#)
            || matches(#"^\s*(?:comment|reply)\b"#) {
            if !negated("comment(?:ing)?|repl(?:y|ying)") {
                add(.comment)
            }
        } else if matches(#"\b(?:open|view|show|check|read|see)\s+(?:the\s+)?(?:comments?|replies)\b"#) {
            add(.openComments)
        }
        if matches(#"\b(?:direct message|send (?:a )?dm|dm\b|open (?:dms?|messages|inbox))\b"#) && !negated("dm|messag(?:e|ing)") {
            add(.directMessage)
        }

        // Profile, notifications, back, creation
        if matches(#"\b(?:open|view|visit|go to|check|tap)\s+(?:the\s+|their\s+|this\s+|creator'?s?\s+|channel'?s?\s+|my\s+|own\s+)?(?:profile|channel|account|page)\b"#) {
            add(.openProfile)
        }
        if matches(#"\b(?:open|check|view)\s+(?:my\s+|the\s+)?(?:notifications?|activity)\b"#) {
            add(.openNotifications)
        }
        if matches(#"\b(?:create|publish|compose|make|write)\s+(?:a\s+|new\s+)?(?:post|tweet|reel|short|story|thread)\b"#)
            || matches(#"^\s*tweet\b"#) {
            if !negated("post(?:ing)?|tweet(?:ing)?|publish(?:ing)?") {
                add(.createPost)
            }
        }
        if matches(#"\b(?:go back|navigate back|return to (?:previous|results|feed))\b"#) {
            add(.goBack)
        }
        return actions
    }

    private static func stripQuotedText(_ text: String) -> String {
        var result = ""
        var quote: Character?
        for char in text {
            if let q = quote {
                if char == q { quote = nil; result.append(" ") }
            } else if char == "\"" || char == "“" {
                quote = char == "\"" ? "\"" : "”"
                result.append("\"\"")
            } else {
                result.append(char)
            }
        }
        return result
    }

    // MARK: - TikTok Action Specs

    private static func tikTokSpec(_ kind: SocialActionKind) -> SocialActionSpec? {
        switch kind {
        case .openApp:
            return .init(platform: .tikTok, kind: kind, label: "Open TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Open TikTok from Home/Dock or Spotlight.",
                precondition: "Confirm TikTok is not already foreground.",
                verification: "TikTok feed, search or profile UI is visible.", localGesture: nil)
        case .openFeed:
            return .init(platform: .tikTok, kind: kind, label: "Switch TikTok feed",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap Home tab at bottom-left, then tap For You or Following in the top bar.",
                precondition: "Check which top/bottom tab is active.",
                verification: "Requested feed tab is highlighted with a vertical video playing.", localGesture: nil)
        case .refreshFeed:
            return .init(platform: .tikTok, kind: kind, label: "Refresh feed",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Pull down from upper-middle of the For You/Following feed or tap Home tab.",
                precondition: "Ensure comments or overlays are closed.",
                verification: "A new video loads in the feed.",
                localGesture: .timedDrag(0.5, 0.28, 0.5, 0.78, duration: 0.35, pressDuration: 0, holdDuration: 0))
        case .nextItem:
            return .init(platform: .tikTok, kind: kind, label: "Next TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Swipe up once through the center of the video player.",
                precondition: "Verify a full-screen TikTok video is open with no sheet covering it.",
                verification: "Creator handle or caption changes to a new video.", localGesture: .swipe(.up))
        case .previousItem:
            return .init(platform: .tikTok, kind: kind, label: "Previous TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Swipe down once through the center of the video player.",
                precondition: "Verify a full-screen TikTok video is open with no sheet covering it.",
                verification: "Creator handle or caption changes to the previous video.", localGesture: .swipe(.down))
        case .scrollFeed:
            return .init(platform: .tikTok, kind: kind, label: "Scroll TikTok",
                supportedSurfaces: [.tikTokVideo, .profilePage],
                controlHint: "Swipe up through the middle of the feed or grid.",
                precondition: "Confirm the scrollable list or feed is visible.",
                verification: "New thumbnails or video items move into view.", localGesture: .swipe(.up))
        case .openItem:
            return .init(platform: .tikTok, kind: kind, label: "Open TikTok video",
                supportedSurfaces: [.tikTokVideo, .profilePage],
                controlHint: "Tap a video thumbnail in search results or a creator's profile grid.",
                precondition: "Avoid Sponsored cards or LIVE streams unless requested.",
                verification: "Full-screen vertical player (tikTokVideo) opens.", localGesture: nil)
        case .openProfile:
            return .init(platform: .tikTok, kind: kind, label: "Open TikTok profile",
                supportedSurfaces: [.tikTokVideo, .profilePage],
                controlHint: "Tap the creator's round avatar on the right rail (above the + badge) or their @handle bottom-left; for own profile tap Profile tab at bottom-right.",
                precondition: "Distinguish tapping the avatar (opens profile) from tapping the small red + badge (follows).",
                verification: "Profile page shows handle, Following/Followers/Likes counts, and video grid.", localGesture: nil)
        case .openNotifications:
            return .init(platform: .tikTok, kind: kind, label: "Open Inbox",
                supportedSurfaces: [.tikTokVideo, .directMessages],
                controlHint: "Tap the Inbox tab near bottom-right.",
                precondition: "Confirm bottom navigation bar is visible.",
                verification: "Inbox shows Activity notifications and message threads.", localGesture: nil)
        case .goBack:
            return .init(platform: .tikTok, kind: kind, label: "Go back",
                supportedSurfaces: [.tikTokVideo, .profilePage, .commentsSheet],
                controlHint: "Tap the top-left back chevron (<) or swipe right from the left edge.",
                precondition: "If a sheet is open, close it first.",
                verification: "Previous TikTok screen reappears.", localGesture: nil)
        case .search:
            return .init(platform: .tikTok, kind: kind, label: "Search TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the search magnifier at top-right, focus the search bar (surface=appSearch), type 1-3 short words, and tap a top suggestion or Search/Enter.",
                precondition: "Keep query concise; never paste persona bio text.",
                verification: "Search results screen (surface=searchResults) with Top/Videos/Users tabs appears.", localGesture: nil)
        case .filterSearch:
            return .init(platform: .tikTok, kind: kind, label: "Filter TikTok results",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the requested tab below the search bar: Top, Videos, Users, Sounds, Shop, or LIVE.",
                precondition: "Confirm search results tabs are visible.",
                verification: "The requested tab becomes underlined/selected and updates the results grid.", localGesture: nil)
        case .openTrending:
            return .init(platform: .tikTok, kind: kind, label: "Open sound or hashtag",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the spinning sound disc at bottom-right, the sound title below the caption, or a #hashtag link.",
                precondition: "Verify target sound or hashtag is visible on the player.",
                verification: "Sound or hashtag detail page with matching video grid opens.", localGesture: nil)
        case .watch:
            return .init(platform: .tikTok, kind: kind, label: "Watch TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Use kind=view with surface=tikTokVideo, creator, caption, progress and requested seconds.",
                precondition: "Confirm an unobstructed playing video (not grid, ad, LIVE or paused).",
                verification: "Same creator/caption plays across the interval with changed frames.", localGesture: nil)
        case .pausePlayback:
            return .init(platform: .tikTok, kind: kind, label: "Pause TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Single-tap the center of the video away from side icons and caption.",
                precondition: "Confirm video is currently playing.",
                verification: "Translucent play triangle appears in the center and playback stops.", localGesture: .tap(0.45, 0.45))
        case .resumePlayback:
            return .init(platform: .tikTok, kind: kind, label: "Resume TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Single-tap the center play icon.",
                precondition: "Confirm video is paused (play icon visible).",
                verification: "Play icon disappears and playback resumes.", localGesture: .tap(0.45, 0.45))
        case .toggleMute:
            return .init(platform: .tikTok, kind: kind, label: "Mute / unmute",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap any visible mute/speaker badge if shown, or report if hardware volume is required.",
                precondition: "Look for an on-screen mute indicator.",
                verification: "Audio indicator state changes.", localGesture: nil)
        case .expandCaption:
            return .init(platform: .tikTok, kind: kind, label: "Expand caption",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap 'more' at the end of the bottom-left caption.",
                precondition: "Confirm 'more' is visible in the caption area.",
                verification: "Full caption text expands with a 'less' option.", localGesture: nil)
        case .like:
            return .init(platform: .tikTok, kind: kind, label: "Like TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the heart icon on the right vertical rail (below the creator avatar).",
                precondition: "Check heart color: if already filled red/pink, do NOT tap again — it is already liked.",
                verification: "Heart turns filled red/pink and/or like count increments.", localGesture: nil)
        case .unlike:
            return .init(platform: .tikTok, kind: kind, label: "Unlike TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the filled red heart icon on the right vertical rail.",
                precondition: "Check heart color: only tap if currently filled red/pink.",
                verification: "Heart returns to white outline.", localGesture: nil)
        case .follow:
            return .init(platform: .tikTok, kind: kind, label: "Follow creator",
                supportedSurfaces: [.tikTokVideo, .profilePage],
                controlHint: "On player, tap the small red '+' badge at the bottom of the creator's avatar on the right rail; on profile, tap the red Follow button.",
                precondition: "If no '+' badge is present (or profile shows Following/Friends/Message), creator is already followed — do NOT tap.",
                verification: "'+' badge turns into a checkmark or disappears (or Follow button changes to Following).", localGesture: nil)
        case .unfollow:
            return .init(platform: .tikTok, kind: kind, label: "Unfollow creator",
                supportedSurfaces: [.profilePage],
                controlHint: "Open the creator's profile and tap the Following / person-check button.",
                precondition: "Verify creator is currently followed.",
                verification: "Button changes back to Follow.", localGesture: nil)
        case .save:
            return .init(platform: .tikTok, kind: kind, label: "Bookmark TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the bookmark ribbon icon on the right vertical rail (below the comment bubble).",
                precondition: "Check ribbon color: if already filled gold/yellow, do NOT tap again.",
                verification: "Bookmark ribbon turns filled yellow/gold or 'Added to Favorites' banner appears.", localGesture: nil)
        case .unsave:
            return .init(platform: .tikTok, kind: kind, label: "Remove bookmark",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the filled yellow bookmark ribbon on the right vertical rail.",
                precondition: "Only tap if currently filled yellow/gold.",
                verification: "Bookmark ribbon returns to white.", localGesture: nil)
        case .repost:
            return .init(platform: .tikTok, kind: kind, label: "Repost TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the curved Share arrow at the bottom of the right rail, then tap the yellow Repost button in the share sheet.",
                precondition: "Check if already reposted ('Remove repost' shown) before tapping.",
                verification: "Repost confirmation ('You reposted') appears and sheet closes.", localGesture: nil)
        case .share:
            return .init(platform: .tikTok, kind: kind, label: "Share TikTok",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the curved Share arrow on the right rail, then choose Copy link or the requested recipient.",
                precondition: "Only send to a specific recipient if explicitly requested.",
                verification: "'Link copied' toast or share confirmation appears.", localGesture: nil)
        case .notInterested:
            return .init(platform: .tikTok, kind: kind, label: "Not interested",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Long-press the center of the video (0.7s) to open the context menu, then tap 'Not interested'.",
                precondition: "Verify full-screen video is visible.",
                verification: "Menu closes and feed skips or confirms 'We'll show fewer videos like this'.", localGesture: nil)
        case .openComments:
            return .init(platform: .tikTok, kind: kind, label: "Open comments",
                supportedSurfaces: [.tikTokVideo],
                controlHint: "Tap the speech-bubble Comment icon on the right vertical rail (below the heart).",
                precondition: "Confirm comments sheet is not already open.",
                verification: "Comments sheet (surface=commentsSheet) slides up with comment count and list.", localGesture: nil)
        case .scrollComments:
            return .init(platform: .tikTok, kind: kind, label: "Scroll comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Drag upward inside the comments drawer (from y=0.78 to y=0.36).",
                precondition: "Confirm comments sheet is open.",
                verification: "Lower comments scroll into view while sheet stays open.",
                localGesture: .timedDrag(0.5, 0.78, 0.5, 0.36, duration: 0.28, pressDuration: 0, holdDuration: 0))
        case .closeComments:
            return .init(platform: .tikTok, kind: kind, label: "Close comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Tap the 'X' close button at the top-right of the comments sheet, or tap the dimmed video area above it.",
                precondition: "Confirm comments sheet is open.",
                verification: "Comments drawer closes and full-screen video (tikTokVideo) returns.", localGesture: nil)
        case .comment:
            return .init(platform: .tikTok, kind: kind, label: "Comment on TikTok",
                supportedSurfaces: [.tikTokVideo, .commentsSheet],
                controlHint: "Open comments (or tap 'Add comment...'), focus the text box, type the comment, and tap the red send arrow.",
                precondition: "Only submit when user explicitly requested commenting; never post duplicate comments.",
                verification: "Typed comment appears in the comment list and input field clears.", localGesture: nil)
        case .likeComment:
            return .init(platform: .tikTok, kind: kind, label: "Like comment",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Tap the small heart beside the target comment inside the comments sheet.",
                precondition: "Check that the comment's heart is not already red.",
                verification: "Comment heart fills red and count increments.", localGesture: nil)
        case .directMessage:
            return .init(platform: .tikTok, kind: kind, label: "TikTok Messages",
                supportedSurfaces: [.directMessages, .profilePage],
                controlHint: "Open Inbox tab or tap Message on a user's profile; type and send only if explicitly requested.",
                precondition: "Confirm recipient handle before sending any message.",
                verification: "Message thread opens (and sent bubble appears if sending was requested).", localGesture: nil)
        case .createPost:
            return .init(platform: .tikTok, kind: kind, label: "Create TikTok post",
                supportedSurfaces: [.composer],
                controlHint: "Tap the center '+' button in the bottom bar to open the camera/upload composer.",
                precondition: "Only tap Post/Publish when explicitly requested by the user.",
                verification: "Composer opens (or upload/post confirmation appears if publishing).", localGesture: nil)
        case .dislike, .viewStory, .quote:
            return nil
        }
    }

    // MARK: - Instagram Action Specs

    private static func instagramSpec(_ kind: SocialActionKind) -> SocialActionSpec? {
        switch kind {
        case .openApp:
            return .init(platform: .instagram, kind: kind, label: "Open Instagram",
                supportedSurfaces: [.instagramFeed, .instagramReel],
                controlHint: "Open Instagram from Home/Dock or Spotlight.",
                precondition: "Confirm Instagram is not already foreground.",
                verification: "Instagram feed, Reels, Explore or profile UI is visible.", localGesture: nil)
        case .openFeed:
            return .init(platform: .instagram, kind: kind, label: "Switch Instagram tab",
                supportedSurfaces: [.instagramFeed, .instagramReel],
                controlHint: "Tap bottom tabs: Home (house), Search/Explore (magnifier), Reels (clapperboard), Messages (paper plane), or Profile (avatar).",
                precondition: "If inside a full-screen Reel from search without bottom tabs, tap top-left '<' first.",
                verification: "Requested Instagram tab or feed appears.", localGesture: nil)
        case .refreshFeed:
            return .init(platform: .instagram, kind: kind, label: "Refresh Instagram",
                supportedSurfaces: [.instagramFeed],
                controlHint: "Pull down from upper-middle of the Home feed.",
                precondition: "Confirm Home feed is at or near top.",
                verification: "Refresh spinner runs and feed updates.",
                localGesture: .timedDrag(0.5, 0.28, 0.5, 0.78, duration: 0.35, pressDuration: 0, holdDuration: 0))
        case .nextItem:
            return .init(platform: .instagram, kind: kind, label: "Next Reel / Story",
                supportedSurfaces: [.instagramReel, .instagramStory],
                controlHint: "On Reels, swipe up once through the center; on Stories, tap the right edge (x≈0.84).",
                precondition: "Ensure comments or share sheets are closed.",
                verification: "Creator handle/caption (or Story header) changes to the next item.", localGesture: .swipe(.up))
        case .previousItem:
            return .init(platform: .instagram, kind: kind, label: "Previous Reel / Story",
                supportedSurfaces: [.instagramReel, .instagramStory],
                controlHint: "On Reels, swipe down once through the center; on Stories, tap the left edge (x≈0.16).",
                precondition: "Ensure comments or overlays are closed.",
                verification: "Previous Reel or Story returns.", localGesture: .swipe(.down))
        case .scrollFeed:
            return .init(platform: .instagram, kind: kind, label: "Scroll Instagram",
                supportedSurfaces: [.instagramFeed, .profilePage],
                controlHint: "Swipe up through the middle of the feed or Explore grid.",
                precondition: "Confirm feed or grid is unobstructed.",
                verification: "New posts or thumbnails scroll into view.", localGesture: .swipe(.up))
        case .openItem:
            return .init(platform: .instagram, kind: kind, label: "Open Reel / post",
                supportedSurfaces: [.instagramFeed, .instagramReel, .profilePage],
                controlHint: "Tap a Reel or post tile in Explore, Search results, or a profile grid.",
                precondition: "Skip Sponsored items unless requested.",
                verification: "Selected Reel (instagramReel) or post detail opens.", localGesture: nil)
        case .openProfile:
            return .init(platform: .instagram, kind: kind, label: "Open Instagram profile",
                supportedSurfaces: [.instagramReel, .instagramFeed, .profilePage],
                controlHint: "Tap the creator's avatar or username at bottom-left of a Reel (or top-left of a feed post); for own profile tap bottom-right avatar tab.",
                precondition: "Avoid tapping the Follow button beside the username.",
                verification: "Profile page shows username, posts/followers/following counts, and post grid.", localGesture: nil)
        case .openNotifications:
            return .init(platform: .instagram, kind: kind, label: "Open Activity",
                supportedSurfaces: [.instagramFeed],
                controlHint: "Tap the Heart notification icon in the top-right bar of Instagram Home.",
                precondition: "Navigate to Home tab if top bar is hidden.",
                verification: "Notifications list appears.", localGesture: nil)
        case .goBack:
            return .init(platform: .instagram, kind: kind, label: "Go back",
                supportedSurfaces: [.instagramReel, .instagramFeed, .profilePage],
                controlHint: "Tap the top-left '<' back arrow or swipe right from the left edge.",
                precondition: "Dismiss any open bottom sheet first.",
                verification: "Previous Instagram view returns.", localGesture: nil)
        case .search:
            return .init(platform: .instagram, kind: kind, label: "Search Instagram",
                supportedSurfaces: [.instagramFeed, .instagramReel],
                controlHint: "Tap the Explore magnifier (bottom bar or top-right in Reel search), focus the Search bar (surface=appSearch), type short keywords, and submit/pick a suggestion.",
                precondition: "Keep query concise; confirm focus before typing.",
                verification: "Results appear (surface=searchResults) with For you/Reels/Accounts/Tags tabs.", localGesture: nil)
        case .filterSearch:
            return .init(platform: .instagram, kind: kind, label: "Filter Instagram results",
                supportedSurfaces: [.instagramFeed],
                controlHint: "Tap one of the search result tabs below the bar: For you, Reels, Accounts/Profiles, Audio, or Tags.",
                precondition: "Confirm results tab row is visible.",
                verification: "Selected tab highlights and grid updates.", localGesture: nil)
        case .openTrending:
            return .init(platform: .instagram, kind: kind, label: "Open audio / tag",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the audio pill/square at bottom of a Reel or tap a #hashtag.",
                precondition: "Verify audio or hashtag control is visible.",
                verification: "Audio or tag page with matching Reels opens.", localGesture: nil)
        case .watch:
            return .init(platform: .instagram, kind: kind, label: "Watch Instagram Reel",
                supportedSurfaces: [.instagramReel],
                controlHint: "Use kind=view with surface=instagramReel, creator, caption, progress and requested seconds.",
                precondition: "Confirm full-height playing Reel (not Story, carousel, grid, ad, or open sheet).",
                verification: "Same creator/caption plays across the interval with changed frames.", localGesture: nil)
        case .pausePlayback:
            return .init(platform: .instagram, kind: kind, label: "Pause Reel / Story",
                supportedSurfaces: [.instagramReel, .instagramStory],
                controlHint: "On Instagram Reels, tap-and-hold (longPress 1.5s) in the center or tap the screen if pause-on-tap is shown; note single tap toggles mute on many Reels.",
                precondition: "Observe whether a mute icon or pause overlay responds.",
                verification: "Playback pauses or audio state responds as expected.", localGesture: nil)
        case .resumePlayback:
            return .init(platform: .instagram, kind: kind, label: "Resume Reel",
                supportedSurfaces: [.instagramReel],
                controlHint: "Tap the play icon if paused.",
                precondition: "Confirm video is paused.",
                verification: "Reel resumes playing.", localGesture: nil)
        case .toggleMute:
            return .init(platform: .instagram, kind: kind, label: "Mute / unmute Reel",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the center of the Reel (or speaker icon at bottom-right of a feed video) once.",
                precondition: "Avoid right-side action rail and bottom caption.",
                verification: "Speaker/muted overlay briefly flashes or speaker icon toggles.", localGesture: nil)
        case .expandCaption:
            return .init(platform: .instagram, kind: kind, label: "Expand caption",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the truncated caption line at the bottom-left ('...').",
                precondition: "Confirm caption text is visible at bottom-left.",
                verification: "Expanded caption overlay appears over the lower screen.", localGesture: nil)
        case .viewStory:
            return .init(platform: .instagram, kind: kind, label: "View Instagram Story",
                supportedSurfaces: [.instagramFeed, .instagramStory, .profilePage],
                controlHint: "Tap a story ring at the top of Home feed or a creator's ringed profile avatar; tap right edge to advance or 'X' / swipe down to exit.",
                precondition: "Confirm story ring is visible.",
                verification: "Full-screen Story (instagramStory) opens with top progress segments.", localGesture: nil)
        case .like:
            return .init(platform: .instagram, kind: kind, label: "Like Instagram Reel / post",
                supportedSurfaces: [.instagramReel, .instagramFeed, .instagramStory],
                controlHint: "Tap the Heart icon at the top of the right rail on Reels (or below a feed post, or bottom-right on Stories).",
                precondition: "Check heart fill: if already filled red, do NOT tap again — it is already liked.",
                verification: "Heart turns filled red and/or like count increments.", localGesture: nil)
        case .unlike:
            return .init(platform: .instagram, kind: kind, label: "Unlike Instagram Reel / post",
                supportedSurfaces: [.instagramReel, .instagramFeed, .instagramStory],
                controlHint: "Tap the filled red Heart icon.",
                precondition: "Only tap if the heart is currently filled red.",
                verification: "Heart returns to unfilled outline.", localGesture: nil)
        case .follow:
            return .init(platform: .instagram, kind: kind, label: "Follow account",
                supportedSurfaces: [.instagramReel, .instagramFeed, .profilePage],
                controlHint: "Tap the outlined 'Follow' pill beside the creator's username at bottom-left of a Reel (or blue Follow button on profile).",
                precondition: "If button already reads 'Following' or 'Requested', do NOT tap.",
                verification: "Button changes to 'Following' or 'Requested'.", localGesture: nil)
        case .unfollow:
            return .init(platform: .instagram, kind: kind, label: "Unfollow account",
                supportedSurfaces: [.instagramReel, .profilePage],
                controlHint: "Tap 'Following' button (and confirm 'Unfollow' in the action sheet if shown).",
                precondition: "Verify account currently shows 'Following'.",
                verification: "Button changes back to 'Follow'.", localGesture: nil)
        case .save:
            return .init(platform: .instagram, kind: kind, label: "Save / Bookmark",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the Bookmark ribbon icon on the right rail of a Reel (bottom of icons, above '...') or bottom-right below a feed post.",
                precondition: "Check ribbon fill: if already filled solid white/dark, do NOT tap again.",
                verification: "Bookmark ribbon fills solid and 'Saved' banner briefly appears.", localGesture: nil)
        case .unsave:
            return .init(platform: .instagram, kind: kind, label: "Unsave",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the filled Bookmark ribbon icon.",
                precondition: "Only tap if bookmark ribbon is currently filled.",
                verification: "Bookmark ribbon returns to outline.", localGesture: nil)
        case .repost:
            return .init(platform: .instagram, kind: kind, label: "Repost Reel / post",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the Repost double-arrow icon on the right rail (between Comment and Share paper-plane).",
                precondition: "Check if Repost icon is already highlighted/active before tapping.",
                verification: "Repost icon activates/highlights and count updates or confirmation appears.", localGesture: nil)
        case .share:
            return .init(platform: .instagram, kind: kind, label: "Share Instagram item",
                supportedSurfaces: [.instagramReel, .instagramFeed, .instagramStory],
                controlHint: "Tap the paper-plane Share icon on the right rail (or under post), then choose Copy link or the requested recipient.",
                precondition: "Only send to a recipient if explicitly requested.",
                verification: "Share sheet opens and requested share/copy action confirms.", localGesture: nil)
        case .notInterested:
            return .init(platform: .instagram, kind: kind, label: "Not interested",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the '...' menu button (bottom-right of Reels rail or top-right of feed post), then tap 'Not interested'.",
                precondition: "Confirm '...' menu is visible.",
                verification: "'Not interested' confirmation appears or post hides.", localGesture: nil)
        case .openComments:
            return .init(platform: .instagram, kind: kind, label: "Open comments",
                supportedSurfaces: [.instagramReel, .instagramFeed],
                controlHint: "Tap the speech-bubble Comment icon on the right rail (below Heart) or under a feed post.",
                precondition: "Note: the bottom 'Add comment...' bar on a Reel is a collapsed input, not an open sheet.",
                verification: "Comments drawer (surface=commentsSheet) opens showing 'Comments' header and list.", localGesture: nil)
        case .scrollComments:
            return .init(platform: .instagram, kind: kind, label: "Scroll comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Drag upward inside the comments sheet (from y=0.78 to y=0.36).",
                precondition: "Confirm comments sheet is open.",
                verification: "Additional comments scroll into view.",
                localGesture: .timedDrag(0.5, 0.78, 0.5, 0.36, duration: 0.28, pressDuration: 0, holdDuration: 0))
        case .closeComments:
            return .init(platform: .instagram, kind: kind, label: "Close comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Drag the top grabber bar of the comments sheet downward or tap the dimmed video strip above it.",
                precondition: "Confirm comments sheet is open.",
                verification: "Comments sheet dismisses and Reel/post returns.", localGesture: nil)
        case .comment:
            return .init(platform: .instagram, kind: kind, label: "Comment on Instagram",
                supportedSurfaces: [.instagramReel, .instagramFeed, .commentsSheet],
                controlHint: "Tap the 'Add comment...' field (at bottom of Reel or inside Comments sheet), type the comment, and tap the blue up-arrow/Post button.",
                precondition: "Only post when explicitly requested; never duplicate a posted comment.",
                verification: "New comment appears in the comments sheet and input clears.", localGesture: nil)
        case .likeComment:
            return .init(platform: .instagram, kind: kind, label: "Like comment",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Tap the small heart on the right side of the target comment.",
                precondition: "Check that the comment heart is not already red.",
                verification: "Comment heart fills red.", localGesture: nil)
        case .directMessage:
            return .init(platform: .instagram, kind: kind, label: "Instagram Messages",
                supportedSurfaces: [.directMessages, .profilePage, .instagramFeed],
                controlHint: "Tap the Messages/paper-plane icon or 'Message' on a profile; type and tap Send only when explicitly requested.",
                precondition: "Verify recipient username before sending.",
                verification: "DM thread opens (and sent message appears if requested).", localGesture: nil)
        case .createPost:
            return .init(platform: .instagram, kind: kind, label: "Create Instagram post",
                supportedSurfaces: [.composer],
                controlHint: "Tap '+' to open the Post/Reel/Story creator.",
                precondition: "Only tap Share/Publish when explicitly requested by the user.",
                verification: "Composer opens (or publish confirmation appears if publishing).", localGesture: nil)
        case .dislike, .quote:
            return nil
        }
    }

    // MARK: - YouTube Action Specs

    private static func youtubeSpec(_ kind: SocialActionKind) -> SocialActionSpec? {
        switch kind {
        case .openApp:
            return .init(platform: .youtube, kind: kind, label: "Open YouTube",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Open YouTube from Home/Dock or Spotlight.",
                precondition: "Confirm YouTube is not already foreground.",
                verification: "YouTube Home, Shorts, Search or Watch UI is visible.", localGesture: nil)
        case .openFeed:
            return .init(platform: .youtube, kind: kind, label: "Switch YouTube tab",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap bottom tabs: Home, Shorts, Subscriptions, or You.",
                precondition: "If on a watch page covering tabs, swipe down to minimize video first.",
                verification: "Requested YouTube tab highlights and loads.", localGesture: nil)
        case .refreshFeed:
            return .init(platform: .youtube, kind: kind, label: "Refresh YouTube",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Pull down from upper-middle of Home or Subscriptions feed.",
                precondition: "Confirm feed list is visible.",
                verification: "Refresh spinner runs and new recommendations load.",
                localGesture: .timedDrag(0.5, 0.28, 0.5, 0.78, duration: 0.35, pressDuration: 0, holdDuration: 0))
        case .nextItem:
            return .init(platform: .youtube, kind: kind, label: "Next Short",
                supportedSurfaces: [.youtubeShort],
                controlHint: "Swipe up once through the center of the Shorts player.",
                precondition: "Verify a full-screen YouTube Short (youtubeShort) is playing with no sheet open.",
                verification: "Channel handle or title changes to the next Short.", localGesture: .swipe(.up))
        case .previousItem:
            return .init(platform: .youtube, kind: kind, label: "Previous Short",
                supportedSurfaces: [.youtubeShort],
                controlHint: "Swipe down once through the center of the Shorts player.",
                precondition: "Verify a full-screen YouTube Short is open.",
                verification: "Previous Short returns.", localGesture: .swipe(.down))
        case .scrollFeed:
            return .init(platform: .youtube, kind: kind, label: "Scroll YouTube",
                supportedSurfaces: [.youtubeWatch, .profilePage],
                controlHint: "Swipe up through the middle of Home, Subscriptions, Search results, or below a watch page.",
                precondition: "Confirm scrollable list is visible.",
                verification: "Additional videos scroll into view.", localGesture: .swipe(.up))
        case .openItem:
            return .init(platform: .youtube, kind: kind, label: "Open YouTube video / Short",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .profilePage],
                controlHint: "Tap a Short thumbnail (tall portrait card) or standard video thumbnail in feed/search/channel.",
                precondition: "Skip Sponsored ads unless requested.",
                verification: "Shorts player (youtubeShort) or Watch page (youtubeWatch) opens.", localGesture: nil)
        case .openProfile:
            return .init(platform: .youtube, kind: kind, label: "Open YouTube channel",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .profilePage],
                controlHint: "Tap the channel avatar or @handle (bottom-left on Shorts, under title on Watch page); for own profile tap 'You' tab at bottom-right.",
                precondition: "Avoid tapping the Subscribe button next to the channel name.",
                verification: "Channel page opens showing channel name, subscriber count, and Home/Videos/Shorts tabs.", localGesture: nil)
        case .openNotifications:
            return .init(platform: .youtube, kind: kind, label: "Open Notifications",
                supportedSurfaces: [.youtubeWatch],
                controlHint: "Tap the Bell icon in the top-right bar of YouTube Home.",
                precondition: "Confirm top bar with Bell icon is visible.",
                verification: "Notifications feed appears.", localGesture: nil)
        case .goBack:
            return .init(platform: .youtube, kind: kind, label: "Go back",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .profilePage],
                controlHint: "Tap the top-left '<' back arrow (or swipe down on a watch player to minimize it).",
                precondition: "Close any open comments drawer first.",
                verification: "Previous YouTube screen reappears.", localGesture: nil)
        case .search:
            return .init(platform: .youtube, kind: kind, label: "Search YouTube",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the top-right Search magnifier, focus 'Search YouTube' (surface=appSearch), type short keywords, and tap a suggestion or Search/Enter.",
                precondition: "Keep query concise; verify focus before typing.",
                verification: "Results appear (surface=searchResults) with filter chips (All/Shorts/Videos).", localGesture: nil)
        case .filterSearch:
            return .init(platform: .youtube, kind: kind, label: "Filter YouTube results",
                supportedSurfaces: [.youtubeWatch],
                controlHint: "Tap a filter chip below the search bar: All, Shorts, Videos, Unwatched, or Live.",
                precondition: "Confirm filter chip row is visible.",
                verification: "Selected chip highlights and results update (e.g. Shorts shows tall 2-column grid).", localGesture: nil)
        case .openTrending:
            return .init(platform: .youtube, kind: kind, label: "Open topic / sound",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap a topic chip on Home or the sound square at bottom-right of a Short.",
                precondition: "Verify topic chip or sound icon is visible.",
                verification: "Filtered topic feed or sound page opens.", localGesture: nil)
        case .watch:
            return .init(platform: .youtube, kind: kind, label: "Watch YouTube video / Short",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Use kind=view with surface=youtubeShort (or youtubeWatch for regular videos), creator/channel, title/caption, progress and requested seconds.",
                precondition: "Confirm an unobstructed playing video (not Sponsored ad or paused).",
                verification: "Same channel/title plays across the interval with changed frames.", localGesture: nil)
        case .pausePlayback:
            return .init(platform: .youtube, kind: kind, label: "Pause video",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "On Shorts, single-tap the center; on Watch page, tap the video to reveal controls then tap the center Pause icon.",
                precondition: "Confirm video is playing.",
                verification: "Play icon appears and video pauses.", localGesture: nil)
        case .resumePlayback:
            return .init(platform: .youtube, kind: kind, label: "Resume video",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the center Play icon on the player.",
                precondition: "Confirm video is paused.",
                verification: "Video resumes playback.", localGesture: nil)
        case .toggleMute:
            return .init(platform: .youtube, kind: kind, label: "Mute / unmute",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the speaker/mute icon if visible on an inline preview or player overlay.",
                precondition: "Check for visible speaker button.",
                verification: "Mute icon state changes.", localGesture: nil)
        case .expandCaption:
            return .init(platform: .youtube, kind: kind, label: "Expand description",
                supportedSurfaces: [.youtubeWatch, .youtubeShort],
                controlHint: "On Watch page, tap '...more' under the title; on Shorts, tap the '...' top-right menu -> Description.",
                precondition: "Confirm video title/controls are visible.",
                verification: "Description drawer opens with full video details.", localGesture: nil)
        case .like:
            return .init(platform: .youtube, kind: kind, label: "Like video / Short",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the Thumbs-up icon (top of right rail on Shorts, or in the pill row under title on Watch page).",
                precondition: "Check thumbs-up fill: if already highlighted/filled, do NOT tap again.",
                verification: "Thumbs-up turns filled/highlighted and count updates.", localGesture: nil)
        case .unlike:
            return .init(platform: .youtube, kind: kind, label: "Remove like",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the filled Thumbs-up icon.",
                precondition: "Only tap if thumbs-up is currently filled.",
                verification: "Thumbs-up returns to unfilled outline.", localGesture: nil)
        case .dislike:
            return .init(platform: .youtube, kind: kind, label: "Dislike video / Short",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the Thumbs-down icon (below Thumbs-up on Shorts right rail, or beside Thumbs-up on Watch page).",
                precondition: "Check thumbs-down fill: if already filled, do NOT tap again.",
                verification: "Thumbs-down turns filled/highlighted.", localGesture: nil)
        case .follow:
            return .init(platform: .youtube, kind: kind, label: "Subscribe to channel",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .profilePage],
                controlHint: "Tap the 'Subscribe' pill beside the channel name (bottom-left on Shorts, below video title on Watch page, or top of channel page).",
                precondition: "If button already says 'Subscribed' (with bell icon), do NOT tap.",
                verification: "Button changes to 'Subscribed'.", localGesture: nil)
        case .unfollow:
            return .init(platform: .youtube, kind: kind, label: "Unsubscribe",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .profilePage],
                controlHint: "Tap 'Subscribed' pill, then choose 'Unsubscribe' in the sheet.",
                precondition: "Verify channel currently shows 'Subscribed'.",
                verification: "Button reverts to 'Subscribe'.", localGesture: nil)
        case .save:
            return .init(platform: .youtube, kind: kind, label: "Save to playlist / Watch later",
                supportedSurfaces: [.youtubeWatch, .youtubeShort],
                controlHint: "On Watch page, tap Save (bookmark/playlist icon) in the action row (scroll row left if off-screen); on Shorts, tap top-right '...' -> Save to playlist.",
                precondition: "Check if already marked 'Saved'.",
                verification: "'Saved' confirmation banner or filled Save icon appears.", localGesture: nil)
        case .unsave:
            return .init(platform: .youtube, kind: kind, label: "Remove from saved",
                supportedSurfaces: [.youtubeWatch, .youtubeShort],
                controlHint: "Tap 'Saved' button or playlist checkmark to uncheck.",
                precondition: "Confirm video is currently saved.",
                verification: "Video is unchecked and 'Removed' banner appears.", localGesture: nil)
        case .share:
            return .init(platform: .youtube, kind: kind, label: "Share YouTube video",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap the curved Share arrow on the right rail (Shorts) or action row (Watch page), then choose Copy link or requested target.",
                precondition: "Only send externally when explicitly requested.",
                verification: "Share sheet opens and requested copy/share confirms.", localGesture: nil)
        case .notInterested:
            return .init(platform: .youtube, kind: kind, label: "Don't recommend / Not interested",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "Tap '...' menu on a Short (top-right) or feed card, then tap 'Not interested' or 'Don't recommend this channel'.",
                precondition: "Confirm '...' menu is visible.",
                verification: "Confirmation banner appears or item is removed.", localGesture: nil)
        case .openComments:
            return .init(platform: .youtube, kind: kind, label: "Open comments",
                supportedSurfaces: [.youtubeShort, .youtubeWatch],
                controlHint: "On Shorts, tap the Comment bubble on the right rail; on Watch page, tap the Comments preview card below the action bar.",
                precondition: "Confirm comments drawer is not already open.",
                verification: "Comments sheet (surface=commentsSheet) opens showing 'Comments' header and replies.", localGesture: nil)
        case .scrollComments:
            return .init(platform: .youtube, kind: kind, label: "Scroll comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Drag upward inside the comments sheet (from y=0.78 to y=0.36).",
                precondition: "Confirm comments sheet is open.",
                verification: "More comments scroll into view.",
                localGesture: .timedDrag(0.5, 0.78, 0.5, 0.36, duration: 0.28, pressDuration: 0, holdDuration: 0))
        case .closeComments:
            return .init(platform: .youtube, kind: kind, label: "Close comments",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Tap the 'X' close button at the top-right of the Comments sheet.",
                precondition: "Confirm comments sheet is open.",
                verification: "Comments drawer closes and video returns.", localGesture: nil)
        case .comment:
            return .init(platform: .youtube, kind: kind, label: "Comment on YouTube",
                supportedSurfaces: [.youtubeShort, .youtubeWatch, .commentsSheet],
                controlHint: "Open Comments, tap 'Add a comment...', type the comment, and tap the blue Send arrow.",
                precondition: "Only post when explicitly requested; never duplicate.",
                verification: "Comment appears in the comments sheet.", localGesture: nil)
        case .likeComment:
            return .init(platform: .youtube, kind: kind, label: "Like comment",
                supportedSurfaces: [.commentsSheet],
                controlHint: "Tap the small thumbs-up icon under the target comment.",
                precondition: "Check that comment thumbs-up is not already filled.",
                verification: "Comment thumbs-up fills and count increments.", localGesture: nil)
        case .createPost:
            return .init(platform: .youtube, kind: kind, label: "Create Short / Video",
                supportedSurfaces: [.composer],
                controlHint: "Tap '+' at center of bottom bar to open YouTube creation composer.",
                precondition: "Only upload/publish when explicitly requested.",
                verification: "Creation composer opens.", localGesture: nil)
        case .viewStory, .repost, .quote, .directMessage:
            return nil
        }
    }

    // MARK: - X (Twitter) Action Specs

    private static func xSpec(_ kind: SocialActionKind) -> SocialActionSpec? {
        switch kind {
        case .openApp:
            return .init(platform: .x, kind: kind, label: "Open X",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Open X from Home/Dock or Spotlight.",
                precondition: "Confirm X is not already foreground.",
                verification: "X timeline (xFeed), Explore, post or profile is visible.", localGesture: nil)
        case .openFeed:
            return .init(platform: .x, kind: kind, label: "Switch X feed",
                supportedSurfaces: [.xFeed],
                controlHint: "Tap Home tab at bottom-left, then choose 'For you' or 'Following' tab at the top.",
                precondition: "Confirm Home timeline tabs are visible.",
                verification: "Selected timeline tab is underlined and shows posts.", localGesture: nil)
        case .refreshFeed:
            return .init(platform: .x, kind: kind, label: "Refresh X timeline",
                supportedSurfaces: [.xFeed],
                controlHint: "Pull down from upper-middle of the timeline.",
                precondition: "Confirm timeline is visible.",
                verification: "New posts load at the top of the feed.",
                localGesture: .timedDrag(0.5, 0.28, 0.5, 0.78, duration: 0.35, pressDuration: 0, holdDuration: 0))
        case .nextItem:
            return .init(platform: .x, kind: kind, label: "Next X post",
                supportedSurfaces: [.xFeed],
                controlHint: "Swipe up cleanly through the timeline to move the next post into primary view.",
                precondition: "Confirm X timeline (xFeed) is open.",
                verification: "A different author handle and post text appear at the top of the feed.", localGesture: .swipe(.up))
        case .previousItem:
            return .init(platform: .x, kind: kind, label: "Previous X post",
                supportedSurfaces: [.xFeed],
                controlHint: "Swipe down through the timeline to return to the previous post.",
                precondition: "Confirm X timeline is open.",
                verification: "Earlier post returns into view.", localGesture: .swipe(.down))
        case .scrollFeed:
            return .init(platform: .x, kind: kind, label: "Scroll X feed",
                supportedSurfaces: [.xFeed, .xPost, .profilePage],
                controlHint: "Swipe up through the middle of the timeline, search results, or thread.",
                precondition: "Avoid tapping post links or media while scrolling.",
                verification: "New posts or replies scroll into view.", localGesture: .swipe(.up))
        case .openItem:
            return .init(platform: .x, kind: kind, label: "Open X post / thread",
                supportedSurfaces: [.xFeed, .profilePage],
                controlHint: "Tap the body text of the target post (avoiding links, hashtags, @mentions, or action icons).",
                precondition: "Skip Promoted/Ad posts unless requested.",
                verification: "Post detail view (surface=xPost) opens with full timestamp, metrics, and replies.", localGesture: nil)
        case .openProfile:
            return .init(platform: .x, kind: kind, label: "Open X profile",
                supportedSurfaces: [.xFeed, .xPost, .profilePage],
                controlHint: "Tap the author's round avatar or display name/@handle; for own profile tap your top-left avatar to open the drawer, then tap Profile.",
                precondition: "Distinguish author avatar from own top-left drawer avatar.",
                verification: "Profile page (surface=profilePage) shows @handle, bio, Following/Followers, and Posts/Replies tabs.", localGesture: nil)
        case .openNotifications:
            return .init(platform: .x, kind: kind, label: "Open X Notifications",
                supportedSurfaces: [.xFeed],
                controlHint: "Tap the Bell tab in the bottom navigation bar.",
                precondition: "Confirm bottom navigation bar is visible.",
                verification: "Notifications list (All / Verified / Mentions) appears.", localGesture: nil)
        case .goBack:
            return .init(platform: .x, kind: kind, label: "Go back",
                supportedSurfaces: [.xPost, .profilePage, .directMessages],
                controlHint: "Tap the top-left back arrow (<-) or swipe right from the left edge.",
                precondition: "Dismiss any open sheet first.",
                verification: "Previous X screen returns.", localGesture: nil)
        case .search:
            return .init(platform: .x, kind: kind, label: "Search X",
                supportedSurfaces: [.xFeed],
                controlHint: "Tap the Search magnifier tab in the bottom bar, tap the top Search bar (surface=appSearch), type short keywords, and tap Search/Enter or a suggestion.",
                precondition: "Keep query concise; verify search bar is focused before typing.",
                verification: "Search results (surface=searchResults) open with Top/Latest/People/Media/Lists tabs.", localGesture: nil)
        case .filterSearch:
            return .init(platform: .x, kind: kind, label: "Filter X results",
                supportedSurfaces: [.xFeed],
                controlHint: "Tap one of the search result tabs below the bar: Top, Latest, People, Media, or Lists.",
                precondition: "Confirm search result tabs are visible.",
                verification: "Selected tab becomes underlined and refreshes results.", localGesture: nil)
        case .openTrending:
            return .init(platform: .x, kind: kind, label: "Open X Trending",
                supportedSurfaces: [.xFeed],
                controlHint: "Tap the Search/Explore magnifier tab and tap a Trending topic or hashtag.",
                precondition: "Confirm Explore/Trending list is visible.",
                verification: "Posts for the selected trend or hashtag load.", localGesture: nil)
        case .watch:
            return .init(platform: .x, kind: kind, label: "Read / watch X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "On an X video player use kind=view; on a text/photo post, read the visible author and post text or open xPost to view the thread.",
                precondition: "Verify post is unobstructed and not an ad.",
                verification: "Author handle and post content are clearly observed.", localGesture: nil)
        case .pausePlayback:
            return .init(platform: .x, kind: kind, label: "Pause X video",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the playing video to show playback controls, then tap the Pause button.",
                precondition: "Confirm a video is playing in the post.",
                verification: "Video pauses and Play icon appears.", localGesture: nil)
        case .resumePlayback:
            return .init(platform: .x, kind: kind, label: "Resume X video",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the Play icon on the paused video.",
                precondition: "Confirm video is paused.",
                verification: "Video playback resumes.", localGesture: nil)
        case .toggleMute:
            return .init(platform: .x, kind: kind, label: "Mute / unmute X video",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the speaker icon at the bottom-right corner of the inline X video.",
                precondition: "Confirm speaker icon is visible on the video.",
                verification: "Speaker icon toggles between muted and unmuted.", localGesture: nil)
        case .expandCaption:
            return .init(platform: .x, kind: kind, label: "Show more on X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap 'Show more' at the end of a long X post.",
                precondition: "Confirm 'Show more' link is visible.",
                verification: "Full post text expands or post detail (xPost) opens.", localGesture: nil)
        case .like:
            return .init(platform: .x, kind: kind, label: "Like X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the Heart icon in the action bar directly underneath the target post.",
                precondition: "Check heart color: if already filled pink/red, do NOT tap again.",
                verification: "Heart turns filled pink/red and like count increments.", localGesture: nil)
        case .unlike:
            return .init(platform: .x, kind: kind, label: "Unlike X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the filled pink/red Heart icon under the post.",
                precondition: "Only tap if heart is currently filled pink/red.",
                verification: "Heart returns to grey outline.", localGesture: nil)
        case .follow:
            return .init(platform: .x, kind: kind, label: "Follow X account",
                supportedSurfaces: [.profilePage, .xPost, .xFeed],
                controlHint: "Open the author's profile (or tap '...' on their post -> Follow @handle) and tap the Follow pill.",
                precondition: "If button already reads 'Following', do NOT tap.",
                verification: "Button changes to 'Following'.", localGesture: nil)
        case .unfollow:
            return .init(platform: .x, kind: kind, label: "Unfollow X account",
                supportedSurfaces: [.profilePage, .xPost],
                controlHint: "On profile tap 'Following' and confirm 'Unfollow' in the alert.",
                precondition: "Verify account currently shows 'Following'.",
                verification: "Button reverts to 'Follow'.", localGesture: nil)
        case .save:
            return .init(platform: .x, kind: kind, label: "Bookmark X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the Bookmark ribbon icon under the post (in the action bar beside Share, or inside xPost detail).",
                precondition: "Check bookmark color: if already filled blue, do NOT tap again.",
                verification: "Bookmark ribbon fills blue and 'Added to your Bookmarks' toast appears.", localGesture: nil)
        case .unsave:
            return .init(platform: .x, kind: kind, label: "Remove X bookmark",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the filled blue Bookmark icon under the post.",
                precondition: "Only tap if bookmark icon is currently blue.",
                verification: "Bookmark icon returns to outline.", localGesture: nil)
        case .repost:
            return .init(platform: .x, kind: kind, label: "Repost (Retweet)",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the Repost double-arrow icon under the post, then tap 'Repost' in the popup sheet.",
                precondition: "Check repost arrows: if already green, post is already reposted — do NOT tap.",
                verification: "Repost arrows turn green and count increments.", localGesture: nil)
        case .quote:
            return .init(platform: .x, kind: kind, label: "Quote post on X",
                supportedSurfaces: [.xFeed, .xPost, .composer],
                controlHint: "Tap the Repost arrows under the post, choose 'Quote', type the requested commentary, and tap 'Post'.",
                precondition: "Only submit when explicitly requested by the user.",
                verification: "Quote composer closes and 'Your post was sent' banner appears.", localGesture: nil)
        case .share:
            return .init(platform: .x, kind: kind, label: "Share X post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the Share icon at bottom-right of the post action bar, then choose Copy link or requested option.",
                precondition: "Only send to a recipient when explicitly requested.",
                verification: "Share sheet opens and requested copy/share confirms.", localGesture: nil)
        case .notInterested:
            return .init(platform: .x, kind: kind, label: "Not interested in post",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the '...' icon at top-right of the post, then tap 'Not interested in this post'.",
                precondition: "Confirm target post's '...' menu is visible.",
                verification: "Post collapses with feedback confirmation.", localGesture: nil)
        case .openComments:
            return .init(platform: .x, kind: kind, label: "Open X replies",
                supportedSurfaces: [.xFeed, .xPost],
                controlHint: "Tap the post body (not a link) to open xPost and view the replies thread below.",
                precondition: "Confirm target post is visible.",
                verification: "Post detail (xPost) opens with replies listed below.", localGesture: nil)
        case .scrollComments:
            return .init(platform: .x, kind: kind, label: "Scroll X replies",
                supportedSurfaces: [.xPost, .commentsSheet],
                controlHint: "Swipe up through the replies thread below the main post.",
                precondition: "Confirm post detail / replies thread is open.",
                verification: "Further replies scroll into view.", localGesture: .swipe(.up))
        case .closeComments:
            return .init(platform: .x, kind: kind, label: "Close X thread",
                supportedSurfaces: [.xPost, .commentsSheet],
                controlHint: "Tap the top-left back arrow to return from the post thread to the timeline.",
                precondition: "Confirm xPost detail is open.",
                verification: "X timeline (xFeed) returns.", localGesture: nil)
        case .comment:
            return .init(platform: .x, kind: kind, label: "Reply on X",
                supportedSurfaces: [.xFeed, .xPost, .composer],
                controlHint: "Tap the Reply bubble under the post (or 'Post your reply' bar in xPost), type the reply text, and tap the blue 'Reply' button.",
                precondition: "Only submit when user explicitly requested replying; never duplicate.",
                verification: "Reply composer closes and reply appears or confirmation toast shows.", localGesture: nil)
        case .likeComment:
            return .init(platform: .x, kind: kind, label: "Like X reply",
                supportedSurfaces: [.xPost, .commentsSheet],
                controlHint: "Tap the Heart icon underneath the target reply inside xPost.",
                precondition: "Check that reply heart is not already pink/red.",
                verification: "Reply heart fills pink/red.", localGesture: nil)
        case .directMessage:
            return .init(platform: .x, kind: kind, label: "X Messages (DMs)",
                supportedSurfaces: [.directMessages, .profilePage, .xFeed],
                controlHint: "Tap the Envelope tab at bottom-right (or envelope icon on a profile); type and send only if explicitly requested.",
                precondition: "Verify recipient handle before sending.",
                verification: "DM conversation opens (and sent message appears if requested).", localGesture: nil)
        case .createPost:
            return .init(platform: .x, kind: kind, label: "Create X post",
                supportedSurfaces: [.xFeed, .composer],
                controlHint: "Tap the blue floating '+' compose button at bottom-right -> Post, type text, and tap 'Post' at top-right.",
                precondition: "Only publish when explicitly requested by the user.",
                verification: "Composer closes and post appears / confirmation banner shows.", localGesture: nil)
        case .dislike, .viewStory:
            return nil
        }
    }
}
