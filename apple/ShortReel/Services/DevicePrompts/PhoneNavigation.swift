import Foundation

/// A new stream or connection invalidates decisions even if the same phone reconnects.
struct PhoneControlRoute: Equatable, Sendable {
    let deviceID: String
    let physicalID: String
    let sourceID: String
    let stream: UUID
    let connection: UUID
}

/// Per-run child state of the Agent. Only the runner can commit an observation or dispatch
/// an input. The controller never retains coordinates across turns.
actor PhoneNavigation {
    enum Destination: Equatable, Sendable {
        case home, leaveSettings, menu, spotlight, back, switcher, nextVideo, previousVideo, app(String)

        var isVideoStep: Bool { self == .nextVideo || self == .previousVideo }

        var goal: String {
            switch self {
            case .home: "Go to the Home Screen"
            case .leaveSettings: "Leave Settings and return to the Home Screen"
            case .menu: "Open the AssistiveTouch menu"
            case .spotlight: "Open Spotlight"
            case .back: "Go back one screen using the visible Back control"
            case .switcher: "Open the App Switcher"
            case .nextVideo: "Show the next video in the current vertical feed"
            case .previousVideo: "Show the previous video in the current vertical feed"
            case .app(let name): "Open \(name)"
            }
        }
    }

    struct Intent: Sendable {
        let destination: Destination
        let resumeTask: Bool

        init?(_ goal: String) {
            // Keep the original objective intact for the persona and the follow-up turn.
            // Only strip speech fillers in command positions, never inside an app name.
            guard goal.count <= DevicePromptPlanner.maximumPromptLength else { return nil }
            var input = goal.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            // Conditions, corrections and negations can change what the first clause means.
            guard input.range(of: #"(?i)\b(?:if|unless|until|instead|except|before|after|actually|or|not|no|never|don['’]?t|cancel|i mean|scratch that)\b"#,
                              options: .regularExpression) == nil else { return nil }
            let preface = #"(?i)^(?:hey|okay|ok|uh+|um+|please|just|can you|could you|would you|i (?:want|need) you to|i(?:['’]d| would) like you to|go ahead and)(?:, *| )"#
            for _ in 0..<6 {
                guard let prefix = input.range(of: preface, options: .regularExpression) else { break }
                input.removeSubrange(prefix)
            }
            input = input.replacingOccurrences(
                of: #"(?i)^(?:open|launch) (?:new )?(?:uh+|um+),? (?=(?:open|launch) )"#,
                with: "", options: .regularExpression)
            // "Up and hold" is one iOS system gesture, not two feed actions.
            if input.range(of: #"(?i)^swipe up from (?:the )?bottom(?: edge)? and hold(?: to (?:open|show) (?:the )?app switcher)?[.!?]*$"#,
                           options: .regularExpression) != nil {
                destination = .switcher
                resumeTask = false
                return
            }
            let split = input.range(of: #"(?i)(?:[,\.] *|\s+)(?:and then|then|and)\b"#, options: .regularExpression)
            if let split {
                let followUp = input[split.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !followUp.isEmpty else { return nil }
                // "Open X and Y" can be one app name or two alternatives.
                if !input[split].lowercased().contains("then"),
                   followUp.range(of: #"(?i)^(?:please |just )?(?:open|go|return|look|find|search|browse|watch|see|show|check|read|tell|give|select|pick|choose|use|do|follow|unfollow|subscribe|unsubscribe|like|unlike|dislike|save|unsave|bookmark|repost|retweet|quote|share|comment|reply|leave|write|post|tweet|pause|resume|mute|unmute|refresh|skip|next|previous|close|dismiss|dm|message|scroll|swipe|tap|click|type|wait|play|start|run|review|summarize|report|let)\b"#,
                                  options: .regularExpression) == nil { return nil }
            }
            let first = String(input[..<(split?.lowerBound ?? input.endIndex)])
                .replacingOccurrences(of: #"(?i)^(open|launch)(?:, *| )(?:up(?:, *| ))?(?:(?:uh+|um+)(?:, *| )){0,3}"#,
                                      with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)(?:,? (?:please|for me))?[.!?]*$"#, with: "", options: .regularExpression)
            switch first.lowercased() {
            case "open instagram reels", "open reels", "launch instagram reels":
                destination = .app("Instagram")
                resumeTask = true
                return
            case "open youtube shorts", "open shorts", "launch youtube shorts":
                destination = .app("YouTube")
                resumeTask = true
                return
            default: break
            }
            resumeTask = split != nil
            switch first.lowercased() {
            case "open assistivetouch", "open assistivetouch menu", "open the assistivetouch menu",
                 "open assistive touch", "open assistive touch menu", "open the assistive touch menu",
                 "open top level menu", "open the top level menu", "open top-level menu", "open the top-level menu",
                 "open assistivetouch top level menu", "open the assistivetouch top level menu":
                destination = .menu
            case "go back home", "go back to the home screen", "return to the home screen", "take me home",
                 "open home screen", "open the home screen", "press home", "press the home button",
                 "swipe up to go home", "swipe up from the bottom to go home", "take us home",
                 "go to the iphone home screen", "go to my home screen", "get me home":
                destination = .home
            case "close settings", "exit settings", "leave settings":
                destination = .leaveSettings
            case "go back", "back", "go back one screen", "navigate back":
                destination = .back
            case "open app switcher", "open the app switcher", "show app switcher", "show the app switcher",
                 "show recent apps", "show open apps":
                destination = .switcher
            case "open spotlight", "show spotlight", "open system search", "open spotlight search",
                 "swipe down for spotlight":
                destination = .spotlight
            case "next video", "show the next video", "show me the next video", "go to the next video",
                 "skip this video", "swipe to the next video", "swipe up to the next video",
                 "next reel", "next short", "next tiktok", "next youtube short", "next instagram reel",
                 "go to the next reel", "go to the next short", "swipe up to go to the next video":
                destination = .nextVideo
            case "previous video", "previous reel", "previous short", "previous tiktok",
                 "go to the previous video", "show the previous video", "go back one video":
                destination = .previousVideo
            case "open control center", "open control centre", "open notification center", "open notification centre",
                 "open notifications", "open app library", "open keyboard", "open customize top level menu",
                 "open customize top-level menu", "open assistivetouch settings", "open assistive touch settings":
                // System surfaces need the current layout and edge geometry.
                // Don't launch Spotlight and search for an app with this name.
                return nil
            default:
                guard let plan = try? DevicePromptPlanner.plan(first), plan.actions.count == 1 else { return nil }
                switch plan.actions[0] {
                case .home: destination = .home
                case .openApp(let raw):
                    let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".! "))
                    // An ambiguous object inside an app belongs to the general planner.
                    guard (1...60).contains(name.count),
                          name.range(of: #"(?i)^(?:the |my |a |an |this |that |https?[:/]|www\.|menu\b|document\b|link\b|file\b|profile\b|first\b|last\b|next\b|camera roll\b|uh+\b|um+\b|up$|please$)"#, options: .regularExpression) == nil,
                          name.range(of: #"^[A-Za-z0-9][A-Za-z0-9&+.' -]*$"#, options: .regularExpression) != nil,
                          name.split(separator: " ").count <= 5 else { return nil }
                    let canonical: String = switch name.lowercased() {
                    case "tik tok", "tiktok": "TikTok"
                    case "twitter", "x": "X"
                    case "instagram", "ig": "Instagram"
                    case "youtube", "yt": "YouTube"
                    default: name
                    }
                    destination = .app(canonical)
                default: return nil
                }
            }
        }
    }

    typealias State = PhoneScreenObservation.State
    typealias Effect = PhoneInteractionDecision.Effect
    nonisolated let intent: Intent
    private let route: PhoneControlRoute
    private let launch: [PhoneTransactionPlan.State]
    private var visits: [State: Int] = [:]
    private var previousPage: SettingsPage?
    private var previousVideo: Set<String> = []
    // Button 2 is mapped by iOS. Never send the host's double-swipe Home key.
    static let button2 = PhonePromptAction.press(.assistiveTouch)
    static let homeSwipe = PhonePromptAction.timedDrag(0.5, 1, 0.5, 0.1,
        duration: 0.32, pressDuration: 0.08, holdDuration: 0)
    private static let backSwipe = PhonePromptAction.timedDrag(0.01, 0.5, 0.76, 0.5,
        duration: 0.3, pressDuration: 0.05, holdDuration: 0)

    init(intent: Intent, route: PhoneControlRoute) {
        self.intent = intent
        self.route = route
        if case .app(let app) = intent.destination {
            launch = PhoneTransactionCompiler.launchStates(app: app, opened: "$done")
        } else {
            launch = []
        }
    }

    func commit(_ result: PhoneInteractionDecision, snapshot: PhoneAppSnapshot) throws {
        guard result.frameID == snapshot.frame.id, snapshot.frame.sourceID == route.sourceID else {
            throw PhoneVisionError.staleFrame
        }
        guard case .action = result.decision else { return }
        let state = result.observation.state
        previousPage = Scene(snapshot).settingsPage
        previousVideo = result.observation.video?.identity ?? []
        visits[state, default: 0] += 1
        guard visits[state, default: 0] <= (state == .spotlight ? 7 : 4) else {
            throw PhonePromptPlanningError.needsClarification("Navigation kept returning to the same screen. Check the phone before continuing.")
        }
    }

    private func command(_ state: String, _ branch: String) throws -> PhonePromptAction {
        guard let command = launch.first(where: { $0.id == state })?.branches.first(where: { $0.id == branch })?.command,
              let action = try command.resolved() else { throw PhoneTransactionError.invalidPlan }
        return action
    }

    /// Return nil for uncertain geometry. In that case the model sees this very frame.
    func propose(_ snapshot: PhoneAppSnapshot, pending: PhoneVisionStep?, priorChecks: Int = 0,
                 model: PhoneInteractionDecision? = nil, inspection: PhoneScreenObservation? = nil) throws -> PhoneInteractionDecision? {
        let frame = snapshot.frame
        guard frame.sourceID == route.sourceID else { throw PhoneVisionError.sourceChanged }
        if let model, model.frameID != frame.id { throw PhoneVisionError.staleFrame }
        let scene = Scene(snapshot)
        let destination = intent.destination
        let app: String? = if case .app(let name) = destination { name } else { nil }
        let input = pending?.input
        let menuRequest = input == Self.button2
        let isTap: Bool = if case .tap = input { true } else { false }
        let homeTap = isTap && pending?.pageState == State.assistiveTouch.rawValue
        let iconTap = isTap && (pending?.pageState == State.home.rawValue || pending?.pageState == State.spotlight.rawValue)
        let state = scene.state ?? inspection?.state ?? model?.observation.state
        let observed = scene.evidence ?? inspection?.evidence ?? model?.observation.evidence ?? "Waiting for a readable screen."
        let video = scene.video ?? inspection?.video
        let foreground = scene.appName ?? model?.foregroundAppName
        func response(_ decision: PhoneVisionDecision, _ expected: String = "", effect: Effect = .succeeded) -> PhoneInteractionDecision {
            .init(frameID: frame.id, observation: .init(state: state ?? .unknown,
                appCardsVisible: state == .appSwitcher, evidence: observed, video: video), decision: decision,
                previousEffect: pending == nil ? .none : effect, effectEvidence: observed, expectedChange: expected)
        }
        func act(_ action: PhonePromptAction, _ why: String, _ expected: String, effect: Effect = .succeeded) -> PhoneInteractionDecision {
            response(.action(action, reason: why), expected, effect: effect)
        }
        func stop(_ reason: String) -> PhoneInteractionDecision {
            response(.needsInput(reason), effect: .uncertain)
        }
        if scene.blocked { return stop("Check the lock or permission prompt on this iPhone before continuing.") }
        if destination.isVideoStep {
            guard let video, video.isValid, !video.identity.isEmpty, state == .foregroundApp else {
                if inspection == nil && model == nil && (state == nil || scene.player != nil) { return nil }
                return stop("I couldn’t identify a full-screen video and its caption on this iPhone.")
            }
            let next = destination == .nextVideo
            let action = next ? (scene.player?.next ?? .swipe(.up)) : (scene.player?.previous ?? .swipe(.down))
            let direction = next ? "next" : "previous"
            if pending == nil {
                return act(action, "Show the \(direction) video.", "A different creator or caption appears in the feed.")
            }
            guard input == action, !previousVideo.isEmpty else { return stop("I couldn’t verify the previous video.") }
            if pending?.screenChanged == true && !PhoneWatchChecks.sameItem(video.identity, previousVideo) {
                return response(.finished("The \(direction) video is visible."))
            }
            if priorChecks >= 2 { return stop("The video still looks the same. I stopped after one swipe.") }
            return response(.wait(seconds: 0.3, reason: "Checking the \(direction) video…"), effect: .uncertain)
        }
        guard let state else { return nil }
        if state == .dialog || state == .unknown || state == .homeEditing {
            if state == .unknown, let model, case .wait = model.decision {
                return response(model.decision, effect: .uncertain)
            }
            return stop("Check the current screen on this iPhone. Navigation paused before sending input.")
        }
        if destination == .switcher {
            if state == .appSwitcher, model?.observation.appCardsVisible == true {
                return response(.finished("The App Switcher is visible."))
            }
            if pending != nil {
                return response(.wait(seconds: 0.35, reason: "Waiting for app previews…"), effect: .uncertain)
            }
            guard state == .home || state == .foregroundApp else { return stop("Close the current overlay first.") }
            return act(.press(.appSwitcher), "Open the App Switcher.", "App preview cards appear.")
        }
        if destination == .spotlight {
            if state == .spotlight { return response(.finished("Spotlight is open.")) }
            if pending != nil {
                return response(.wait(seconds: 0.3, reason: "Waiting for Spotlight…"), effect: .uncertain)
            }
            guard state == .home || state == .foregroundApp else { return stop("Close the current overlay first.") }
            return act(.press(.search), "Open iPhone system search.", "Spotlight appears.")
        }
        if destination == .back {
            guard state == .foregroundApp else { return stop("I couldn’t identify an app page to go back from.") }
            if pending != nil {
                if let previousPage, let page = scene.settingsPage {
                    if previousPage.parent == page, pending?.screenChanged == true {
                        return response(.finished("Returned to \(page.rawValue)."))
                    }
                    if previousPage == page {
                        return response(.wait(seconds: 0.3, reason: "Checking the previous screen…"), effect: .uncertain)
                    }
                    return stop("Settings opened a different page than expected.")
                }
                guard let model else { return nil }
                if case .wait = model.decision { return response(model.decision, effect: .uncertain) }
                if pending?.screenChanged == true, model.isDirect || model.previousEffect == .succeeded,
                   case .finished(let message) = model.decision { return response(.finished(message)) }
                return stop("The previous screen could not be verified. Check the phone before stepping back again.")
            }
            if let back = scene.back {
                return act(back, "Tap the visible Back button.", "The previous page appears.")
            }
            if let page = scene.settingsPage {
                guard let parent = page.parent else { return stop("Settings is already at the top level.") }
                return act(Self.backSwipe, "Swipe right from the left edge.", "\(parent.rawValue) appears.")
            }
            guard let model else { return nil }
            if case .wait = model.decision { return model }
            guard case .action(.tap(let x, let y), _) = model.decision else {
                return stop("No visible Back control could be identified.")
            }
            return act(.tap(x,y), "Tap the observed Back control.", "The previous page appears.")
        }
        if menuRequest && state != .assistiveTouch && state != .home {
            // Give a delayed menu time to appear. Never toggle it a second time.
            // Small changes such as a pointer can move pixels on the same Settings page.
            let samePage = previousPage != nil && previousPage == scene.settingsPage && pending?.beforeFrame.map {
                !PhoneScreenComparison.sceneChanged(PhoneScreenComparison.screenFingerprint($0.cgImage),
                                                    PhoneScreenComparison.screenFingerprint(frame.cgImage))
            } == true
            if priorChecks >= 2, state == .foregroundApp, pending?.pageState == State.foregroundApp.rawValue,
               pending?.screenChanged == false || samePage,
               destination == .home || destination == .leaveSettings || app != nil {
                return act(Self.homeSwipe, "Swipe up from the bottom edge to go Home.",
                           "The Home Screen appears.", effect: .failed)
            }
            return response(.wait(seconds: 0.35, reason: "Waiting for AssistiveTouch…"), effect: .uncertain)
        }
        if input == Self.homeSwipe && state != .home && state != .assistiveTouch {
            if priorChecks < 2 {
                return response(.wait(seconds: 0.3, reason: "Checking for the Home Screen…"), effect: .uncertain)
            }
            return stop("Home didn’t appear. Check this iPhone’s AssistiveTouch Button 2 assignment.")
        }
        if homeTap && state != .home {
            return response(.wait(seconds: 0.35, reason: "Waiting for the Home Screen…"), effect: .uncertain)
        }
        if case .assistiveTouch = state {
            guard pending == nil || menuRequest || input == Self.homeSwipe else { return stop("Check the open AssistiveTouch menu.") }
            if destination == .menu { return response(.finished("The AssistiveTouch menu is open.")) }
            if let tap = scene.menuHome {
                return act(tap, "Choose Home in the visible AssistiveTouch menu.", "The Home Screen and Dock appear.")
            }
            if let model, model.observation.state == .assistiveTouch, case .action(.tap(let x, let y), _) = model.decision {
                return act(.tap(x,y), "Choose Home in the observed menu.", "The Home Screen and Dock appear.")
            }
            return model == nil ? nil : stop("Home could not be located in this phone’s AssistiveTouch menu.")
        }
        if state == .home {
            if destination == .home || destination == .leaveSettings {
                return response(.finished("The Home Screen is visible."))
            }
            if destination == .menu {
                guard !menuRequest else { return stop("Check the AssistiveTouch button assignment. It returned Home.") }
                return act(Self.button2, "Show the AssistiveTouch menu.", "The AssistiveTouch menu opens.")
            }
            if input == .press(.search) || input == .swipe(.down) {
                return response(.wait(seconds: 0.35, reason: "Waiting for Spotlight…"), effect: .uncertain)
            }
            guard !iconTap || pending?.pageState == State.home.rawValue else { return stop("The app launch returned to Home unexpectedly.") }
            if let app, !iconTap {
                if let tap = scene.icon(named: app) {
                    return act(tap, "Open the labeled \(app) icon.", "The \(app) interface appears in the foreground.")
                }
                // Unlabeled Dock icons and customized layouts need visual grounding.
                guard let model else { return nil }
                guard model.observation.state == .home else { return stop("The Home Screen could not be confirmed.") }
                switch model.decision {
                case .action(.tap(let x, let y), _):
                    return act(.tap(x,y), "Open the observed \(app) icon or Search control.", "\(app) or system search opens.")
                case .wait, .needsInput: return response(model.decision, effect: .uncertain)
                default: break
                }
            }
            if iconTap {
                guard let model else { return nil }
                if case .wait = model.decision { return response(model.decision, effect: .uncertain) }
                if model.isDirect && priorChecks < 2 {
                    return response(.wait(seconds: 0.3, reason: "Checking whether the app opened…"), effect: .uncertain)
                }
                guard model.previousEffect == .failed || (model.isDirect && pending?.screenChanged == false) else {
                    return stop("Check whether the app has finished opening.")
                }
            }
            let search = try command("launcher", "absent")
            return act(search, "Use Spotlight from Home.", "System search opens with its search field focused.",
                       effect: iconTap ? .failed : .succeeded)
        }
        if state == .spotlight {
            if let app {
                if input == .press(.search) || input == .swipe(.down) || pending == nil {
                    if scene.emptySearch && scene.keyboardVisible {
                        return act(try command("replace", "selected"), "Enter the app name in the empty Spotlight field.",
                                   "Spotlight shows results for \(app).")
                    }
                }
                guard let model else { return nil }
                guard model.observation.state == .spotlight else { return stop("Verify the focused Spotlight field.") }
                switch model.decision {
                case .action(.typeText(let text), _) where text.caseInsensitiveCompare(app) == .orderedSame:
                    if case .typeText = input { return stop("Inspect the existing query before retyping.") }
                    return act(.typeText(text), "Enter the requested app name.", "Spotlight shows results for \(app).")
                case .action(.press(.selectAll), _):
                    if input == .press(.selectAll) { return stop("I couldn’t confirm the Spotlight selection.") }
                    return act(.press(.selectAll), "Select the current query.", "The search text is selected.")
                case .action(.tap(let x, let y), _):
                    if iconTap && pending?.screenChanged == false { return stop("The app did not open from Spotlight.") }
                    return act(.tap(x,y), "Tap the visible Spotlight target.", "Spotlight changes or \(app) opens.")
                case .wait, .needsInput: return response(model.decision, effect: .uncertain)
                default: return stop("Select an installed app in Spotlight or verify the current search field.")
                }
            }
        }
        if state == .foregroundApp, let app {
            if foreground == nil, let model, model.isDirect, case .finished(let message) = model.decision,
               pending == nil || (iconTap && pending?.screenChanged == true) {
                return response(.finished(message))
            }
            if foreground?.caseInsensitiveCompare(app) == .orderedSame {
                guard pending == nil || iconTap else { return stop("Verify which app is in the foreground.") }
                if let model, pending != nil, !model.isDirect && model.previousEffect != .succeeded { return stop("The app launch could not be verified.") }
                return response(.finished("\(app) is open."))
            }
            if iconTap {
                if let model, case .wait = model.decision { return response(model.decision, effect: .uncertain) }
                return model == nil ? nil : stop("The requested app could not be confirmed in the foreground.")
            }
            guard model?.isDirect == true || foreground?.isEmpty == false else {
                return model == nil ? nil : stop("Identify the foreground app before switching apps.")
            }
            if let model, model.isDirect {
                switch model.decision {
                case .wait, .needsInput: return response(model.decision, effect: .uncertain)
                default: break
                }
            }
        }
        if destination == .leaveSettings, foreground != "Settings" {
            return model == nil ? nil : stop("Settings is not in the foreground.")
        }
        guard pending == nil else { return stop("The phone changed unexpectedly during navigation.") }
        let open = try app == nil ? Self.button2 : command("start", "app")
        return act(open, "Use this phone’s assigned AssistiveTouch button.", "The AssistiveTouch menu or Home Screen appears.")
    }
}

extension PhoneNavigation {
    private enum SettingsPage: String {
        case root = "Settings", general = "General", about = "About", accessibility = "Accessibility"
        case touch = "Touch", assistiveTouch = "AssistiveTouch", customize = "Customize Top Level Menu"

        var parent: Self? {
            switch self {
            case .root: nil
            case .general, .accessibility: .root
            case .about: .general
            case .touch: .accessibility
            case .assistiveTouch: .touch
            case .customize: .assistiveTouch
            }
        }
    }

    nonisolated static func directResult(_ action: PhonePromptAction, before: PhoneAppSnapshot,
                                         after: PhoneAppSnapshot) -> String {
        let current = Scene(after)
        if action == homeSwipe {
            return current.state == .home ? "Home Screen verified" : "Home gesture sent · check the preview"
        }
        let prior = Scene(before)
        if prior.player != nil, prior.player == current.player, let first = prior.video, let last = current.video,
           !first.identity.isEmpty, !last.identity.isEmpty, !PhoneWatchChecks.sameItem(first.identity, last.identity) {
            return "Video changed"
        }
        return "Swipe sent · check the preview"
    }

    nonisolated static func menuTestResult(_ snapshot: PhoneAppSnapshot) -> String {
        switch Scene(snapshot).state {
        case .assistiveTouch: "Button 2 opened the menu. For one-press Home, choose Home on this iPhone."
        case .home: "Home Screen detected. Confirm only the selected iPhone went Home."
        default: "I couldn’t verify Home or the menu in the USB preview. Check Button 2 on this iPhone."
        }
    }

    /// OCR boxes have a top-left origin. A single label never identifies a screen.
    private struct Scene {
        typealias Text = PhoneAppSnapshot.Text
        let words: [Text]
        let aspect: Double
        let state: State?
        let evidence: String?
        let appName: String?
        let blocked: Bool
        let emptySearch: Bool
        let keyboardVisible: Bool
        let menuHome: PhonePromptAction?
        private(set) var settingsPage: SettingsPage?
        private(set) var back: PhonePromptAction?
        private(set) var video: PhoneScreenObservation.Video?
        private(set) var player: PhoneInteractionIndex?

        init(_ snapshot: PhoneAppSnapshot) {
            // textRegions has already applied the fast Vision confidence threshold.
            // Use multiple labels and their layout for corroboration. Fast recognition
            // can score every correctly recognized label at exactly 0.5.
            let labels = snapshot.text.filter {
                $0.width > 0 && $0.height > 0 && $0.x >= 0 && $0.y >= 0 &&
                    $0.x + $0.width <= 1 && $0.y + $0.height <= 1
            }
            let ratio = Double(snapshot.frame.pixelWidth) / Double(snapshot.frame.pixelHeight)
            words = labels
            aspect = ratio
            func normalized(_ label: Text) -> String {
                label.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    .replacingOccurrences(of: "‑", with: "-").replacingOccurrences(of: "‐", with: "-")
            }
            let names = Set(labels.map(normalized))
            func unique(_ name: String) -> Text? {
                let hits = labels.filter { normalized($0) == name }
                return hits.count == 1 ? hits[0] : nil
            }
            let locked = !names.isDisjoint(with: ["enter passcode", "enter your passcode", "iphone unavailable",
                "security lockout", "face id", "touch id", "allow", "don’t allow", "don't allow", "unlock iphone"])
            // Spotlight itself can show Cancel. Never act on a permission or authentication prompt.
            let search = unique("search")
            let spotlight = names.contains("siri suggestions") && names.contains("show more") && search != nil
            blocked = locked || (!spotlight && names.contains("cancel"))
            keyboardVisible = names.contains("space") && (names.contains("123") || names.contains("return"))
            emptySearch = spotlight && (search?.y ?? 0) > 0.45 && (search?.y ?? 1) < 0.8
            let top = Set(labels.filter { $0.y < 0.2 }.map(normalized))
            let bottom = Set(labels.filter { $0.y > 0.87 }.map(normalized))
            let rows = Set(labels.filter { $0.y > 0.14 && $0.x < 0.35 }.map(normalized))
            let editor = top.contains { $0.replacingOccurrences(of: "-", with: " ").contains("customize top level") }
                || names.contains { $0.contains("tap an icon to change") }
            let menuLabels = names.intersection(["custom", "device", "gestures", "control center", "notification center", "siri"])
            if !editor, let home = unique("home"), menuLabels.count >= 2, (0.1...0.94).contains(home.y) {
                state = .assistiveTouch
                evidence = "Home and multiple AssistiveTouch controls are visible."
                menuHome = .tap(home.x + home.width / 2, home.y + home.height / 2)
                appName = nil
                return
            }
            menuHome = nil
            if let button = unique("back"), button.x < 0.21, (0.04...0.15).contains(button.y) {
                back = .tap(button.x + button.width / 2, button.y + button.height / 2)
            }
            // Large iOS titles can sit below the compact navigation bar. Confirm
            // the title with page-specific rows, including the parent of About.
            if editor {
                settingsPage = .customize
            } else if top.contains("about"),
                      names.intersection(["name", "ios version", "model name", "model number", "serial number"]).count >= 3 {
                settingsPage = .about
            } else if top.contains("settings"),
                      rows.intersection(["wi-fi", "bluetooth", "cellular", "personal hotspot", "battery",
                                         "general", "accessibility", "control center", "display & brightness"]).count >= 3 {
                settingsPage = .root
            } else if top.contains("general"),
                      rows.intersection(["about", "software update", "airdrop", "iphone storage", "carplay"]).count >= 2 {
                settingsPage = .general
            } else if top.contains("accessibility"),
                      rows.intersection(["voiceover", "zoom", "motion", "touch", "spoken content"]).count >= 2 {
                settingsPage = .accessibility
            } else if top.contains("touch"),
                      rows.intersection(["assistivetouch", "reachability", "haptic touch", "touch accommodations"]).count >= 2 {
                settingsPage = .touch
            } else if top.contains("assistivetouch"),
                      rows.intersection(["customize top level menu", "single-tap", "double-tap", "long press", "devices",
                                         "dwell control", "fallback action", "movement tolerance", "hot corners"]).count >= 2 {
                settingsPage = .assistiveTouch
            }
            if let page = settingsPage {
                state = .foregroundApp
                appName = "Settings"
                evidence = "Settings is showing \(page.rawValue)."
                return
            }
            let rail = Set(labels.filter { $0.x > 0.72 && (0.2...0.9).contains($0.y) }.map(normalized))
            if !keyboardVisible, names.isDisjoint(with: ["comments", "send to", "share to", "sponsored", "live now"]),
               let identified = PhoneInteractionIndex.identify(top: top, bottom: bottom, rail: rail) {
                player = identified
                state = .foregroundApp
                appName = identified.appName
                // Only use an unambiguous creator/caption pair above the tab bar.
                // A moving video, updated like count or changing subtitles are insufficient.
                let metadata = labels.filter { $0.x < 0.16 && (0.64...0.88).contains($0.y) }.sorted { $0.y < $1.y }
                if metadata.count == 2, metadata[0].text.hasPrefix("@"),
                   metadata[0].text.split(separator: " ").count == 1, metadata[1].text.split(separator: " ").count >= 3 {
                    video = .init(creator: metadata[0].text, caption: metadata[1].text,
                                  progress: nil, durationSeconds: nil, playing: nil)
                }
                evidence = "The \(identified.appName) player controls are visible."
                return
            }
            appName = nil
            if spotlight {
                state = .spotlight
                evidence = "Spotlight search and Siri Suggestions are visible."
                return
            }
            if let search, (0.76...0.91).contains(search.y), abs(search.x + search.width/2 - 0.5) < 0.07,
               (0.38...0.65).contains(ratio), !names.contains("done"), !names.contains("edit"),
               labels.contains(where: { Self.inGrid($0, labels) }) || Self.hasDock(snapshot.frame, search: search) {
                state = .home
                evidence = "Home Screen Search and an aligned grid or Dock are visible."
                return
            }
            state = nil
            evidence = nil
        }

        // Home can have no grid labels. Look for two or more aligned icon
        // silhouettes directly below a small, centered Search pill. Never use
        // these samples as coordinates for opening a specific app.
        private static func hasDock(_ frame: PhoneScreenFrame, search: Text) -> Bool {
            guard (0.785...0.85).contains(search.y), search.width < 0.21, search.height < 0.035 else { return false }
            let pixels = PhoneScreenComparison.screenFingerprint(frame.cgImage)
            func icon(_ x: Int) -> Bool {
                // The bitmap is 32 × 64, with row zero at the top of the image.
                for top in 55...57 {
                    let rows = (top - 1)...(top + 5)
                    let values = rows.map { y in
                        (Int(pixels[y*32+x-1]) + Int(pixels[y*32+x]) + Int(pixels[y*32+x+1])) / 3
                    }
                    if abs(values[0] - values[1]) > 24,
                       abs(values[5] - values[6]) > 24,
                       abs(values[0] - values[6]) < 35 { return true }
                }
                return false
            }
            return [[5,12,19,26], [9,16,23], [12,19]].contains { $0.filter(icon).count >= 2 }
        }

        private static func inGrid(_ label: Text, _ words: [Text]) -> Bool {
            guard (0.11...0.75).contains(label.y), label.width < 0.24, label.height < 0.045 else { return false }
            let row = words.filter { abs($0.y - label.y) < 0.012 && $0.width < 0.24 }
            let centers = row.map { $0.x + $0.width / 2 }.sorted()
            guard (3...4).contains(centers.count) else { return false }
            return zip(centers, centers.dropFirst()).allSatisfy { (0.19...0.28).contains($1 - $0) }
        }

        func icon(named app: String) -> PhonePromptAction? {
            let hits = words.filter { $0.text.caseInsensitiveCompare(app) == .orderedSame }
            guard hits.count == 1, let label = hits.first, Self.inGrid(label, words) else { return nil }
            // Infer the icon center from its label and the observed horizontal cell spacing.
            let centers = words.filter { abs($0.y - label.y) < 0.012 && $0.width < 0.24 }
                .map { $0.x + $0.width/2 }.sorted()
            let pitch = (centers[centers.count-1] - centers[0]) / Double(centers.count-1)
            return .tap(label.x + label.width / 2, label.y - pitch * 0.4 * aspect)
        }
    }
}
