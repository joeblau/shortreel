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
        case home, leaveSettings, menu, spotlight, back, switcher, app(String)

        var goal: String {
            switch self {
            case .home: "Go to the Home Screen"
            case .leaveSettings: "Leave Settings and return to the Home Screen"
            case .menu: "Open the AssistiveTouch menu"
            case .spotlight: "Open Spotlight"
            case .back: "Go back one screen using the visible Back control"
            case .switcher: "Open the App Switcher"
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
            let split = input.range(of: #"(?i)(?:[,\.] *|\s+)(?:and then|then|and)\b"#, options: .regularExpression)
            if let split {
                let followUp = input[split.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !followUp.isEmpty else { return nil }
                // "Open X and Y" can be one app name or two alternatives.
                if !input[split].lowercased().contains("then"),
                   followUp.range(of: #"(?i)^(?:please |just )?(?:open|go|return|look|find|search|browse|watch|see|show|check|read|tell|give|select|pick|choose|use|do|follow|scroll|swipe|tap|click|type|wait|play|start|run|review|summarize|report|let)\b"#,
                                  options: .regularExpression) == nil { return nil }
            }
            let first = String(input[..<(split?.lowerBound ?? input.endIndex)])
                .replacingOccurrences(of: #"(?i)^(open|launch)(?:, *| )(?:up(?:, *| ))?(?:(?:uh+|um+)(?:, *| )){0,3}"#,
                                      with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)(?:,? (?:please|for me))?[.!?]*$"#, with: "", options: .regularExpression)
            resumeTask = split != nil
            switch first.lowercased() {
            case "open assistivetouch", "open assistivetouch menu", "open the assistivetouch menu",
                 "open assistive touch", "open assistive touch menu", "open the assistive touch menu":
                destination = .menu
            case "go back home", "go back to the home screen", "return to the home screen", "take me home":
                destination = .home
            case "close settings", "exit settings", "leave settings":
                destination = .leaveSettings
            case "go back", "back", "go back one screen", "navigate back":
                destination = .back
            case "open app switcher", "open the app switcher", "show app switcher":
                destination = .switcher
            case "open spotlight", "show spotlight", "open system search":
                destination = .spotlight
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
                    destination = .app(name.lowercased() == "tik tok" ? "TikTok" : name)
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
    private static let homeSwipe = PhonePromptAction.timedDrag(0.5, 0.99, 0.5, 0.1,
        duration: 0.32, pressDuration: 0.08, holdDuration: 0)

    init(intent: Intent, route: PhoneControlRoute) {
        self.intent = intent
        self.route = route
        if case .app(let app) = intent.destination {
            launch = PhoneTransactionCompiler.launchStates(app: app, opened: "$done")
        } else {
            launch = []
        }
    }

    func commit(_ state: State, decision: PhoneVisionDecision) throws {
        if case .wait = decision { return }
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
                 model: PhoneInteractionDecision? = nil) throws -> PhoneInteractionDecision? {
        let frame = snapshot.frame
        guard frame.sourceID == route.sourceID else { throw PhoneVisionError.sourceChanged }
        if let model, model.frameID != frame.id { throw PhoneVisionError.staleFrame }
        let scene = Scene(snapshot)
        let destination = intent.destination
        let app: String? = if case .app(let name) = destination { name } else { nil }
        let input = pending?.input
        let menuRequest = input == .press(.assistiveTouch)
        let homeTap = pending?.pageState == State.assistiveTouch.rawValue
        let iconTap = pending?.pageState == State.home.rawValue || pending?.pageState == State.spotlight.rawValue
        let state = scene.state ?? model?.observation.state
        let observed = scene.evidence ?? model?.observation.evidence ?? "Waiting for a readable screen."
        func response(_ decision: PhoneVisionDecision, _ expected: String = "", effect: Effect = .succeeded) -> PhoneInteractionDecision {
            .init(frameID: frame.id, observation: .init(state: state ?? .unknown,
                appCardsVisible: state == .appSwitcher, evidence: observed), decision: decision,
                previousEffect: pending == nil ? .none : effect, effectEvidence: observed, expectedChange: expected)
        }
        func act(_ action: PhonePromptAction, _ why: String, _ expected: String, effect: Effect = .succeeded) -> PhoneInteractionDecision {
            response(.action(action, reason: why), expected, effect: effect)
        }
        func stop(_ reason: String) -> PhoneInteractionDecision {
            response(.needsInput(reason), effect: .uncertain)
        }
        if scene.blocked { return stop("Check the lock or permission prompt on this iPhone before continuing.") }
        guard let state else { return nil }
        if state == .dialog || state == .unknown || state == .homeEditing {
            if let model, case .wait = model.decision { return model }
            return stop("Check the current screen on this iPhone. Navigation paused before sending input.")
        }
        if destination == .switcher {
            if state == .appSwitcher { return response(.finished("The App Switcher is visible.")) }
            if pending != nil {
                return response(.wait(seconds: 0.35, reason: "Waiting for app previews…"), effect: .uncertain)
            }
            guard state == .home || state == .foregroundApp else { return stop("Close the current overlay first.") }
            return act(.press(.appSwitcher), "Open the App Switcher.", "App preview cards appear.")
        }
        if destination == .back {
            guard let model else { return nil }
            if case .wait = model.decision { return model }
            if pending != nil {
                if model.previousEffect == .succeeded, case .finished = model.decision { return model }
                return stop("The previous screen could not be verified. Check the phone before stepping back again.")
            }
            guard state == .foregroundApp, case .action(.tap, _) = model.decision else {
                return stop("No visible Back control could be identified.")
            }
            return model
        }
        if menuRequest && state != .assistiveTouch && state != .home {
            // Give a delayed menu time to appear. Never toggle it a second time.
            // Only try a single bottom-edge gesture on positively identified,
            // unchanged Settings, with the original route and no visible overlay.
            if priorChecks >= 2, pending?.screenChanged == false, scene.appName == "Settings",
               destination == .home || destination == .leaveSettings || app != nil || destination == .spotlight {
                return act(Self.homeSwipe, "Leave Settings with the Home gesture.",
                           "The Home Screen appears.", effect: .failed)
            }
            return response(.wait(seconds: 0.35, reason: "Waiting for AssistiveTouch…"), effect: .uncertain)
        }
        if input == Self.homeSwipe && state != .home {
            return stop("Settings is still open. Check the AssistiveTouch connection on this iPhone.")
        }
        if homeTap && state != .home {
            return response(.wait(seconds: 0.35, reason: "Waiting for the Home Screen…"), effect: .uncertain)
        }
        if case .assistiveTouch = state {
            guard pending == nil || menuRequest else { return stop("Check the open AssistiveTouch menu.") }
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
                return act(.press(.assistiveTouch), "Show the AssistiveTouch menu.", "The AssistiveTouch menu opens.")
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
                case .wait, .needsInput: return model
                default: break
                }
            }
            if iconTap {
                guard let model else { return nil }
                if case .wait = model.decision { return model }
                guard model.previousEffect == .failed else { return stop("Check whether the app has finished opening.") }
            }
            let search = try app == nil ? PhonePromptAction.swipe(.down) : command("launcher", "absent")
            return act(search, "Use Spotlight from Home.", "System search opens with its search field focused.",
                       effect: iconTap ? .failed : .succeeded)
        }
        if state == .spotlight {
            if destination == .spotlight { return response(.finished("Spotlight is open.")) }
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
                    return model
                case .action(.press(.selectAll), _), .action(.tap, _), .wait, .needsInput: return model
                default: return stop("Select an installed app in Spotlight or verify the current search field.")
                }
            }
        }
        if state == .foregroundApp, let app {
            let foreground = scene.appName ?? model?.foregroundAppName
            if foreground?.caseInsensitiveCompare(app) == .orderedSame {
                guard pending == nil || iconTap else { return stop("Verify which app is in the foreground.") }
                if let model, pending != nil, model.previousEffect != .succeeded { return stop("The app launch could not be verified.") }
                return response(.finished("\(app) is open."))
            }
            if iconTap {
                if let model, case .wait = model.decision { return model }
                return model == nil ? nil : stop("The requested app could not be confirmed in the foreground.")
            }
            guard let foreground, !foreground.isEmpty else {
                return model == nil ? nil : stop("Identify the foreground app before switching apps.")
            }
        }
        if destination == .leaveSettings, scene.appName != "Settings" {
            return model == nil ? nil : stop("Settings is not in the foreground.")
        }
        guard pending == nil else { return stop("The phone changed unexpectedly during navigation.") }
        let open = try app == nil ? PhonePromptAction.press(.assistiveTouch) : command("start", "app")
        return act(open, "Use this phone’s assigned AssistiveTouch button.", "The AssistiveTouch menu or Home Screen appears.")
    }
}

extension PhoneNavigation {
    nonisolated static func menuTestResult(_ snapshot: PhoneAppSnapshot) -> String {
        switch Scene(snapshot).state {
        case .assistiveTouch: "AssistiveTouch menu detected. Confirm it appeared only on the selected iPhone."
        case .home: "Home Screen detected. Confirm button 2 returned only the selected iPhone to Home."
        default: "No menu or Home Screen recognized. Check button 2 on the phone and confirm the USB view shows its effect."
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
            let names = Set(labels.map { $0.text.lowercased() })
            func unique(_ name: String) -> Text? {
                let hits = labels.filter { $0.text.lowercased() == name }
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
            let menuLabels = names.intersection(["custom", "device", "gestures", "control center", "notification center", "siri"])
            if let home = unique("home"), menuLabels.count >= 2, (0.1...0.94).contains(home.y) {
                state = .assistiveTouch
                evidence = "Home and multiple AssistiveTouch controls are visible."
                menuHome = .tap(home.x + home.width / 2, home.y + home.height / 2)
                appName = nil
                return
            }
            menuHome = nil
            if let about = unique("about"), about.y < 0.19,
               names.intersection(["name", "ios version", "model name", "model number", "serial number"]).count >= 3 {
                state = .foregroundApp
                appName = "Settings"
                evidence = "The Settings About page and device information labels are visible."
                return
            }
            // Verify both independent navigation bars, never a caption, icon or app mention.
            let top = Set(labels.filter { $0.y < 0.16 }.map { $0.text.lowercased() })
            let bottom = Set(labels.filter { $0.y > 0.87 }.map { $0.text.lowercased() })
            let rows = Set(labels.filter { $0.y > 0.14 && $0.x < 0.35 }.map { $0.text.lowercased() })
            if top.contains("settings"),
               rows.intersection(["wi-fi", "bluetooth", "cellular", "personal hotspot", "battery",
                                  "general", "accessibility", "control center", "display & brightness"]).count >= 4 {
                state = .foregroundApp
                appName = "Settings"
                evidence = "The Settings title and system settings rows are visible."
                return
            }
            if top.isSuperset(of: ["following", "for you"]), bottom.isSuperset(of: ["home", "inbox", "profile"]),
               bottom.contains("friends") || bottom.contains("shop") {
                state = .foregroundApp
                appName = "TikTok"
                evidence = "The TikTok feed tabs and bottom navigation bar are both visible."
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
               labels.contains(where: { Self.inGrid($0, labels) }) {
                state = .home
                evidence = "An aligned app grid and the Home Screen Search control are visible."
                return
            }
            state = nil
            evidence = nil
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
