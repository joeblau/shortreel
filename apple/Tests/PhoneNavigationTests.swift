import Foundation
import CoreGraphics
import ImageIO
import CoreText

@main @MainActor enum PhoneNavigationTests {
    typealias T = TransactionTestSupport
    typealias Text = PhoneAppSnapshot.Text

    static func label(_ name: String, _ x: Double = 0.5, _ y: Double = 0.4) -> Text {
        .init(text: name, x: x - 0.07, y: y, width: 0.14, height: 0.02)
    }
    static var about: [Text] { [label("About", 0.5, 0.08), label("Model Name"), label("Name"), label("iOS Version")] }
    static var menu: [Text] { [label("Home", 0.51, 0.63), label("Custom"), label("Device")] }
    static func grid(_ name: String = "TikTok") -> [Text] {
        [label("Search", 0.5, 0.82), label("Notes", 0.15, 0.3), label(name, 0.38, 0.3), label("Clock", 0.61, 0.3)]
    }

    static func portrait(after: Date, source: String, shade: Int, changedTarget: Bool = false) throws -> PhoneScreenFrame {
        let w = 144, h = 312
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let level = 0.2 + 0.15 * Double(shade % 4)
        context.setFillColor(red: level, green: level, blue: level, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        if changedTarget {
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 60, y: 144, width: 24, height: 24))
        }
        let image = context.makeImage()!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw T.Failure.assertion("Fixture encoding failed") }
        return .init(id: UUID(), capturedAt: max(Date(), after.addingTimeInterval(0.000_001)),
            pixelWidth: w, pixelHeight: h, jpegData: data as Data, cgImage: image, sourceID: source)
    }

    @MainActor final class Rig {
        let phone: String
        var route: PhoneControlRoute
        var scenes: [[Text]]
        var inputs: [PhonePromptAction] = []
        var prompts: [String] = []
        var checkpoints: [PhoneTransactionCheckpoint] = []
        var metrics = PhoneRunMetrics()
        var active = false
        var invalidate: (@MainActor () -> Void)?
        var modelDelay = 0
        var captureDelay = 0
        var veto = false
        var model: ((PhoneAppSnapshot, [PhoneVisionStep]) async throws -> PhoneInteractionDecision)?
        var inspect: ((PhoneScreenFrame) async throws -> PhoneScreenObservation)?
        var dispatched: ((PhonePromptAction) -> Void)?
        var frameSource: String?
        var baseline = false
        var fast = false
        var unchangedAfterButton = false

        init(_ phone: String = "SR1", _ screens: [[Text]] = [about, menu, grid(), []]) {
            self.phone = phone
            route = .init(deviceID: phone, physicalID: "USB-\(phone)", sourceID: "preview-\(phone)", stream: UUID(), connection: UUID())
            scenes = screens
        }

        func frame(_ after: Date) async throws -> PhoneScreenFrame {
            if captureDelay > 0 { try await Task.sleep(for: .milliseconds(captureDelay)) }
            let unchanged = unchangedAfterButton && inputs == [.press(.assistiveTouch)]
            return try portrait(after: after, source: frameSource ?? route.sourceID, shade: unchanged ? 0 : inputs.count)
        }

        func run(_ goal: String = "open TikTok", persona: PersonaProfile? = nil) async throws -> String {
            let control = PhoneVisualRunner.Control(route: { self.route }, setActive: { self.active = $0 },
                watch: { _, callback in self.invalidate = callback }, unwatch: { self.invalidate = nil },
                targetIsCurrent: { _, _ in !self.veto })
            let runner = PhoneVisualRunner(capture: { try await self.frame($0) },
                decide: { _,_,_ in throw T.Failure.injected }, perform: { _ in throw T.Failure.injected },
                blockedReason: { nil }, maximumSteps: 10, inspect: inspect, control: baseline ? nil : control,
                interactiveInput: .init(perform: { action in
                    self.inputs.append(action)
                    self.dispatched?(action)
                }, captureAfterInput: { after, before in
                    try T.expect(before.sourceID == self.route.sourceID, "Crossed input and preview")
                    return try await self.frame(after)
                }), fastDirectLoop: fast, introspect: { frame in
                    .init(frame: frame, text: self.scenes[min(self.scenes.count - 1, self.inputs.count)])
                }, interact: { request, snapshot, history in
                    self.prompts.append(request)
                    if self.modelDelay > 0 { try await Task.sleep(for: .milliseconds(self.modelDelay)) }
                    if let model = self.model { return try await model(snapshot, history) }
                    return Self.result(snapshot, .finished("The TikTok interface is visible."), history.last?.observedEffect == nil && !history.isEmpty ? .succeeded : .none)
                })
            return try await runner.run(goal: goal, persona: persona, onTransactionCheckpoint: { self.checkpoints.append($0) },
                                        onMetrics: { self.metrics = $0 }, onProgress: { _ in }, onStep: { _ in })
        }
        static func result(_ snapshot: PhoneAppSnapshot, _ decision: PhoneVisionDecision,
                           _ effect: PhoneInteractionDecision.Effect = .none,
                           _ state: PhoneScreenObservation.State = .foregroundApp, app: String? = "TikTok") -> PhoneInteractionDecision {
            let expected: String
            if case .action = decision { expected = "A visible transition" } else { expected = "" }
            return .init(frameID: snapshot.frame.id, observation: .init(state: state, appCardsVisible: state == .appSwitcher,
                evidence: "Fixture screen"), decision: decision, previousEffect: effect, effectEvidence: "Fixture evidence",
                expectedChange: expected, foregroundAppName: app)
        }
    }

    static func main() async throws {
        try await launch()
        try await conversationalLaunch()
        try await recovery()
        try await systemOperations()
        try await dockDetection()
        try await videoNavigation()
        try await freshness()
        try await motionPreflight()
        try await concurrency()
        try await validation()
        try await renderedNavigation()
        print("Navigation tests passed (About, menu, Home, Spotlight, handoff, delayed frames, failed input, identity, invalidation, isolation)")
        if ProcessInfo.processInfo.environment["SHORTREEL_TEST_TIMING"] == "1" { try await benchmark() }
    }

    static func conversationalLaunch() async throws {
        let commands: [(String, PhoneNavigation.Destination)] = [
            ("I want you to open up uh TikTok", .app("TikTok")),
            ("Open new uh open Instagram.", .app("Instagram")),
            ("close settings", .leaveSettings),
            ("Hey, can you please go ahead and open up, um, Tik Tok for me?", .app("TikTok")),
            ("Okay, I’d like you to launch the Google Maps app.", .app("Google Maps")),
            ("Could you just open up the Assistive Touch menu?", .menu),
            ("Open top level menu", .menu),
            ("Take us home", .home),
            ("Show the next video", .nextVideo),
            ("Please go back to the Home Screen.", .home),
            ("Press the Home button", .home),
            ("Swipe up from the bottom to go home", .home),
            ("Swipe up from the bottom and hold.", .switcher),
            ("Show recent apps", .switcher),
            ("Swipe down for Spotlight", .spotlight),
            ("Um, would you go back please?", .back),
            ("I need you to open Spotlight.", .spotlight),
            ("Hey, open up the App Switcher!", .switcher)
        ]
        for (goal, destination) in commands {
            let intent = PhoneNavigation.Intent(goal)
            try T.expect(intent?.destination == destination && intent?.resumeTask == false, "Wrong destination for \(goal)")
        }
        for ambiguous in ["Don't open TikTok", "I don’t want you to open up TikTok", "Open TikTok and then don't open it",
                          "Open TikTok or YouTube", "Open TikTok and YouTube", "Open TikTok and then",
                          "Open TikTok if it’s already installed", "Open TikTok and actually use Safari instead",
                          "Can you open up uh", "Open up", "I want you to open the document", "Can you open my profile?",
                          "Read the sentence ‘open TikTok’", "Hey, go ahead and do not open TikTok",
                          "Open Control Center", "Open Notification Center", "Open App Library",
                          "Open Customize Top Level Menu", "Open AssistiveTouch settings", "Next video if it's over",
                          "Swipe up from the bottom and hold if the video ends"] {
            try T.expect(PhoneNavigation.Intent(ambiguous) == nil, "Unsafe or ambiguous shortcut for \(ambiguous)")
        }

        let feed = [label("Following",0.35,0.08), label("For You",0.63,0.08),
            label("Home",0.1,0.92), label("Friends",0.28,0.92), label("Inbox",0.7,0.92), label("Profile",0.9,0.92)]
        let launch = Rig("SR1", [about, menu, grid(), feed])
        _ = try await launch.run("I want you to open up uh TikTok.")
        try T.expect(launch.inputs.count == 3 && launch.prompts.isEmpty, "A spoken launch waited on the model")

        let task = "I want you to open up uh TikTok and look for six videos that you'd be interested in."
        let persona = PersonaProfile(category: "Gardener", description: "Interested in container gardens")
        let mixed = Rig("SR2", [about, grid(), feed])
        mixed.model = { snapshot, history in
            try T.expect(snapshot.persona == persona && history.count >= 2 && history[1].observedEffect != nil,
                         "The follow-up lost its persona or arrived before launch verification")
            if history.count == 2 {
                try T.expect(snapshot.viewingContext?.contains("in-app search") == true, "No persona search after launch")
                return Rig.result(snapshot, .action(.tap(0.93,0.09), reason: "Open Search"))
            }
            if history.count == 3 {
                var query = Rig.result(snapshot, .action(.typeText("container gardens"), reason: "Search"), .succeeded)
                query.contentSurface = .appSearch
                return query
            }
            var results = Rig.result(snapshot, .finished("Six matching results are visible."), .succeeded)
            results.contentSurface = .searchResults
            return results
        }
        _ = try await mixed.run(task, persona: persona)
        try T.expect(mixed.inputs.count == 4 && mixed.prompts == [task, task, task], "Lost original spoken objective")
    }

    static func launch() async throws {
        let first = Rig()
        _ = try await first.run()
        try T.expect(first.inputs.count == 3 && first.inputs[0] == .press(.assistiveTouch), "Guessed a tap on About")
        try T.expect(first.inputs[1] == .tap(0.51,0.64), "Home control was not grounded")
        guard case .tap(let x, let y) = first.inputs[2] else { throw T.Failure.assertion("No icon tap") }
        try T.expect(abs(x-0.38) < 0.01 && y < 0.3 && y > 0.2, "App icon was not grounded in this frame")
        try T.expect(first.prompts.count == 1 && first.metrics.localDecisions == 3 && first.metrics.verifiedInputSeconds?.count == 3,
                     "Routine transitions required model calls or were not verified")
        try T.expect(!first.active && first.invalidate == nil && first.checkpoints.last?.status == .completed, "Leaked run state")
        let direct = Rig("SR2", [about, grid()])
        _ = try await direct.run("go home")
        try T.expect(direct.inputs == [.press(.assistiveTouch)] && direct.prompts.isEmpty, "Mapped Home was followed by a redundant menu press")
        let already = Rig("SR1", [[]])
        _ = try await already.run()
        try T.expect(already.inputs.isEmpty, "Reopened foreground app")
        let mixed = Rig()
        _ = try await mixed.run("Open TikTok and read the title")
        try T.expect(mixed.prompts == ["Open TikTok", "Open TikTok and read the title"], "Navigation did not return to the original task")
        let fallback = Rig("SR2", [[], menu, grid(), []])
        fallback.model = { snapshot, history in
            if history.isEmpty { return Rig.result(snapshot, .action(.tap(0.50,0.81), reason: "Try a floating button"), app: "Settings") }
            return Rig.result(snapshot, .finished("Visible TikTok"), .succeeded)
        }
        _ = try await fallback.run()
        try T.expect(fallback.inputs == first.inputs, "Model bypassed the deterministic AssistiveTouch route")
        let video = Rig("SR1", [grid(), [label("Following",0.35,0.08), label("For You",0.63,0.08),
            label("Home",0.1,0.92), label("Friends",0.28,0.92), label("Inbox",0.7,0.92), label("Profile",0.9,0.92)]])
        _ = try await video.run()
        try T.expect(video.inputs.count == 1 && video.prompts.isEmpty, "Verified feed chrome required a model call")
        let switcher = Rig("SR1", [about, []])
        switcher.model = { snapshot, _ in Rig.result(snapshot, .finished("Cards"), .succeeded, .appSwitcher) }
        _ = try await switcher.run("Open the app switcher")
        try T.expect(switcher.inputs == [.press(.appSwitcher)], "App Switcher was treated as an app")
        let back = Rig("SR1", [about, []])
        back.model = { snapshot, history in
            history.isEmpty ? Rig.result(snapshot, .action(.tap(0.06,0.12), reason: "Back"), app:"Settings")
                : Rig.result(snapshot, .finished("Previous page is visible"), .succeeded, app:"Settings")
        }
        _ = try await back.run("Go back")
        guard back.inputs.count == 1, case .timedDrag(let x1, _, let x2, _, _, _, _) = back.inputs.first,
              x1 < 0.03, x2 > 0.65 else { throw T.Failure.assertion("Expected one Back gesture from About") }
        let query = Rig("SR1", [grid("Photos"), [label("Siri Suggestions"), label("Show More"), label("Search", 0.5, 0.68), label("space"), label("123")], [], []])
        query.model = { snapshot, history in
            switch history.count {
            case 0: return Rig.result(snapshot, .action(.press(.search), reason: "Open search"), .none, .home)
            case 2: return Rig.result(snapshot, .action(.tap(0.31,0.21), reason: "Installed TikTok"), .succeeded, .spotlight)
            default: return Rig.result(snapshot, .finished("TikTok foreground"), .succeeded)
            }
        }
        _ = try await query.run()
        try T.expect(query.inputs == [.press(.search), .typeText("TikTok"), .tap(0.31,0.21)], "Wrong Spotlight flow")
    }

    static func recovery() async throws {
        let settings = [label("Settings", 0.5, 0.09), label("Wi-Fi", 0.2, 0.17),
            label("Bluetooth", 0.2, 0.22), label("Battery", 0.2, 0.31), label("General", 0.2, 0.4)]
        let close = Rig("SR2", [settings, settings, grid()])
        close.fast = true
        close.unchangedAfterButton = true
        let result = try await close.run("close settings")
        try T.expect(result.contains("Home Screen") && close.prompts.isEmpty && close.inputs.count == 2 &&
                     close.inputs.first == .press(.assistiveTouch), "Settings did not reach a verified Home by a different route")
        guard case .timedDrag(_, let startY, _, let endY, _, _, _) = close.inputs.last,
              startY > 0.97, endY < 0.2 else { throw T.Failure.assertion("Missing single bottom-edge recovery") }
        let menuOnly = Rig("SR2", [settings])
        menuOnly.fast = true
        menuOnly.unchangedAfterButton = true
        try await T.rejects { _ = try await menuOnly.run("Open AssistiveTouch") }
        try T.expect(menuOnly.inputs == [.press(.assistiveTouch)], "A menu-only request tried to leave Settings")

        let dock = Rig("SR1", [[label("Search", 0.5, 0.82)], []])
        dock.fast = true
        dock.model = { snapshot, history in
            .init(frameID: snapshot.frame.id, observation: .init(state: history.isEmpty ? .home : .foregroundApp,
                  appCardsVisible: false, evidence: history.isEmpty ? "Dock" : "Instagram feed"),
                  decision: history.isEmpty ? .action(.tap(0.72, 0.92), reason: "Instagram") : .finished("Instagram is open."),
                  isDirect: true)
        }
        _ = try await dock.run("Open new uh open Instagram.")
        try T.expect(dock.prompts == ["Open Instagram", "Open Instagram"] && dock.inputs == [.tap(0.72, 0.92)],
                     "Sparse Dock lost the cleaned launch request or guessed coordinates")
        let delayed = Rig("SR1", [about, about, grid(), []])
        delayed.dispatched = { [weak delayed] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                delayed?.scenes[1] = menu
            }
        }
        _ = try await delayed.run()
        try T.expect(delayed.inputs.filter { $0 == .press(.assistiveTouch) }.count == 1, "Toggled a delayed menu closed")
        let missing = Rig("SR1", [about])
        try await T.rejects { _ = try await missing.run() }
        try T.expect(missing.inputs == [.press(.assistiveTouch)] && missing.checkpoints.last?.requiresReview == false,
                     "An unverified menu press replayed or left a blocking review")
        let locked = Rig("SR1", [about + [label("Enter Passcode")]])
        try await T.rejects { _ = try await locked.run() }
        try T.expect(locked.inputs.isEmpty, "Sent input through a lock")
        let otherApp = Rig("SR1", [grid(), []])
        otherApp.model = { snapshot, _ in Rig.result(snapshot, .finished("Success"), .succeeded, app: "TikTok Studio") }
        try await T.rejects { _ = try await otherApp.run() }
        try T.expect(otherApp.inputs.count == 1, "Confused a different app with its target")
        let retry = Rig("SR1", [[]])
        retry.model = { snapshot, history in
            if history.isEmpty { return Rig.result(snapshot, .action(.tap(0.5,0.81), reason: "Open details")) }
            if history.count == 2 { return Rig.result(snapshot, .finished("Verified"), .succeeded) }
            if history[0].observedEffect == nil {
                return Rig.result(snapshot, .action(.tap(0.51,0.82), reason: "Same location"), .failed)
            }
            return Rig.result(snapshot, .action(.tap(0.2,0.2), reason: "Use the alternate control"))
        }
        _ = try await retry.run("Read the title")
        try T.expect(retry.inputs == [.tap(0.5,0.81),.tap(0.2,0.2)] && retry.metrics.recoveryCount == 1, "Replayed a nearby failed tap")
    }

    static func systemOperations() async throws {
        let settings = [label("Settings", 0.17, 0.17), label("Wi‑Fi", 0.2, 0.47),
                        label("Bluetooth", 0.2, 0.53), label("Battery", 0.2, 0.69)]
        let general = [label("General", 0.5, 0.09), label("About", 0.2, 0.21), label("Software Update", 0.2, 0.32)]
        let direct = Rig("SR2", [settings, grid()])
        direct.fast = true
        _ = try await direct.run("go home")
        try T.expect(direct.inputs == [.press(.assistiveTouch)] && direct.prompts.isEmpty, "Large Settings title missed")

        // Missing OCR throughout. The direct model proposes the same incorrect tap
        // on each turn. Surface observations must still drive a single Home request.
        let visual = Rig("SR2", [[]])
        visual.fast = true
        visual.unchangedAfterButton = true
        visual.model = { snapshot, history in
            let data = try JSONSerialization.data(withJSONObject: [
                "kind": "act", "actions": [["kind": "tap", "x": 0.5, "y": 0.81]],
                "surface": history.count == 2 ? "home" : "settings"
            ] as [String: Any])
            return try PhoneInteractionDecision.decode(data, goal: "Go Home", frame: snapshot.frame)
        }
        _ = try await visual.run("Go Home")
        guard visual.inputs.count == 2, visual.inputs.first == .press(.assistiveTouch),
              case .timedDrag(_, 1, _, _, _, _, 0) = visual.inputs.last else {
            throw T.Failure.assertion("An OCR miss dropped the Home operation")
        }
        let sparse = Rig("SR1", [settings, [label("Search", 0.5, 0.82)]])
        sparse.fast = true
        sparse.model = { snapshot, _ in
            .init(frameID: snapshot.frame.id, observation: .init(state: .home, appCardsVisible: false, evidence: "Dock"),
                  decision: .action(.press(.assistiveTouch), reason: "Unnecessary toggle"), isDirect: true)
        }
        _ = try await sparse.run("close settings")
        try T.expect(sparse.inputs == [.press(.assistiveTouch)] && sparse.prompts.count == 1, "Sparse Home retriggered a press")
        let editor = [label("Customize Top Level Menu", 0.5, 0.08)] + menu
        let realMenu = Rig("SR2", [editor, menu, grid()])
        realMenu.fast = true
        _ = try await realMenu.run("Go Home")
        try T.expect(realMenu.inputs == [.press(.assistiveTouch), .tap(0.51,0.64)] && realMenu.prompts.isEmpty,
                     "Edited the menu instead of opening it")
        let top = Rig("SR2", [settings, menu])
        _ = try await top.run("open top level menu")
        try T.expect(top.inputs == [.press(.assistiveTouch)], "Menu request navigated Settings")
        let back = Rig("SR1", [about + [label("Back", 0.11, 0.087)], general])
        _ = try await back.run("Go back")
        try T.expect(back.inputs.count == 1 && back.prompts.isEmpty, "Back was not locally verified")
        guard case .tap(let x, _) = back.inputs[0], x < 0.2 else { throw T.Failure.injected }
        let noBack = Rig("SR1", [settings])
        try await T.rejects { _ = try await noBack.run("go back") }
        try T.expect(noBack.inputs.isEmpty, "Back gestured from top level")
        let wrong = Rig("SR1", [about, settings])
        try await T.rejects { _ = try await wrong.run("go back") }
        try T.expect(wrong.inputs.count == 1, "Stepped back twice")
        let spotlight = [label("Search", 0.5, 0.6), label("Siri Suggestions"), label("Show More")]
        for start in [settings, grid(), spotlight] {
            let search = Rig("SR1", [start, spotlight])
            search.fast = true
            _ = try await search.run("Open Spotlight")
            try T.expect(search.inputs == (start == spotlight ? [] : [.press(.search)]) && search.prompts.isEmpty,
                         "Spotlight used a detour through Home or toggled off")
        }
        let switcher = Rig("SR1", [settings, []])
        switcher.fast = true
        switcher.model = { snapshot, _ in
            .init(frameID: snapshot.frame.id, observation: .init(state: .appSwitcher, appCardsVisible: true, evidence: "Cards"),
                  decision: .finished("Cards"), isDirect: true)
        }
        _ = try await switcher.run("show recent apps")
        try T.expect(switcher.inputs == [.press(.appSwitcher)], "Switcher input replayed")
        for surface in ["unknown", "dialog", "homeEditing"] {
            let blocked = Rig("SR1", [[]])
            blocked.fast = true
            blocked.model = { snapshot, _ in
                let data = try JSONSerialization.data(withJSONObject: ["kind": "done", "surface": surface])
                return try PhoneInteractionDecision.decode(data, goal: "Go Home", frame: snapshot.frame)
            }
            try await T.rejects { _ = try await blocked.run("Go Home") }
            try T.expect(blocked.inputs.isEmpty, "Sent Home on an unsafe surface")
        }
    }

    static func dockDetection() async throws {
        let source = "fixture"
        let route = PhoneControlRoute(deviceID: "phone", physicalID: "USB", sourceID: source, stream: UUID(), connection: UUID())
        let controller = PhoneNavigation(intent: PhoneNavigation.Intent("Go home")!, route: route)
        let context = CGContext(data: nil, width: 320, height: 640, bitsPerComponent: 8, bytesPerRow: 1280,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 640))
        for hasDock in [false, true] {
            if hasDock {
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                for x in [65, 135, 205] { context.fill(CGRect(x: x, y: 24, width: 50, height: 50)) }
            }
            let frame = PhoneScreenFrame(id: UUID(), capturedAt: .now, pixelWidth: 320, pixelHeight: 640,
                                         jpegData: Data(), cgImage: context.makeImage()!, sourceID: source)
            let snapshot = PhoneAppSnapshot(frame: frame, text: [label("Search",0.5,0.815)])
            let result = try await controller.propose(snapshot, pending: nil)
            try T.expect(hasDock ? result?.observation.state == .home : result == nil,
                         "Sparse Home must have icon evidence in addition to Search")
        }
    }

    static func videoNavigation() async throws {
        func feed(_ creator: String, _ caption: String) -> [Text] {
            [label("Following",0.35,0.08), label("For You",0.63,0.08), label("Home",0.1,0.92),
             label("Friends",0.28,0.92), label("Inbox",0.7,0.92), label("Profile",0.9,0.92),
             label(creator,0.16,0.75), label(caption,0.16,0.81)]
        }
        let first = feed("@gardener", "Planting a tomato")
        let second = feed("@chef", "Making a sandwich")
        let local = Rig("SR1", [first, second])
        local.fast = true
        _ = try await local.run("Next video")
        try T.expect(local.inputs == [.swipe(.up)] && local.prompts.isEmpty, "Next video should advance once")
        let same = Rig("SR2", [first])
        same.fast = true
        try await T.rejects { _ = try await same.run("Next video") }
        try T.expect(same.inputs == [.swipe(.up)], "Motion alone advanced or repeated the swipe")
        let previous = Rig("SR1", [second, first])
        _ = try await previous.run("Previous video")
        try T.expect(previous.inputs == [.swipe(.down)], "Previous video reversed the finger direction")
        let indexed: [(PhoneInteractionIndex, [Text])] = [
            (.tikTok, [label("Search",0.85,0.08), label("Search · tutorial",0.25,0.89), label("Add comment…",0.25,0.94)]),
            (.instagram, [label("Reels",0.25,0.08), label("Original audio",0.2,0.9), label("Share",0.9,0.66)]),
            (.youtube, [label("Shorts",0.2,0.08), label("Dislike",0.9,0.55), label("Share",0.9,0.69)])
        ]
        for (player, controls) in indexed {
            let one = controls + [label("@tutorials",0.16,0.74),label("Drawing a circle",0.16,0.8)]
            let two = controls + [label("@tutorials",0.16,0.74),label("Painting a landscape",0.16,0.8)]
            let routine = Rig(player.appName, [one, two])
            routine.fast = true
            _ = try await routine.run("Next video")
            try T.expect(routine.inputs == [player.next] && routine.prompts.isEmpty, "Did not use \(player.appName) controls")
            let overlay = Rig(player.appName, [one + [label("Comments")]])
            overlay.inspect = { _ in .init(state: .dialog, appCardsVisible: false, evidence: "Comments sheet") }
            try await T.rejects { _ = try await overlay.run("Next video") }
            try T.expect(overlay.inputs.isEmpty, "Swiped an open comments sheet")
        }
        for (request, app) in [("Open YouTube Shorts", "YouTube"), ("Open Instagram Reels", "Instagram")] {
            let intent = PhoneNavigation.Intent(request)
            try T.expect(intent?.destination == .app(app) && intent?.resumeTask == true,
                         "Attempted to launch a player tab as an app")
        }
        let other = Rig("SR2", [about])
        try await T.rejects { _ = try await other.run("Next video") }
        try T.expect(other.inputs.isEmpty, "Scrolled Settings to advance a video")
        let visual = Rig("SR2", [[]])
        visual.fast = true
        visual.inspect = { [weak visual] _ in
            let before = visual?.inputs.isEmpty == true
            return .init(state: .foregroundApp, appCardsVisible: false, evidence: "Full-screen Reel",
                         video: .init(creator: before ? "creator1" : "creator2", caption: before ? "one" : "two",
                                      progress: nil, durationSeconds: nil, playing: true))
        }
        _ = try await visual.run("Next reel")
        try T.expect(visual.inputs == [.swipe(.up)] && visual.prompts.isEmpty, "Did not verify the new Reel")
    }

    static func motionPreflight() async throws {
        // Exercise the runner's side of the motion exception separately from the
        // pixel classifier. Even a permissive classifier cannot authorize a
        // dialog, gesture, missing target or unverified previous action.
        enum Scenario: CaseIterable { case toolbar, dialog, swipe, moved, pending }
        for scenario in Scenario.allCases {
            let rig = Rig("fixture", [[]])
            let tap = PhonePromptAction.tap(0.125, 0.11)
            var grants = 0
            let control = PhoneVisualRunner.Control(route: { rig.route },
                targetIsCurrent: { _, _ in scenario != .moved },
                permitsMotion: { _, _ in grants += 1; return true })
            let runner = PhoneVisualRunner(capture: { try await rig.frame($0) },
                decide: { _, _, _ in throw T.Failure.injected },
                perform: { rig.inputs.append($0) }, blockedReason: { nil },
                control: control, isCurrent: { _ in
                    scenario == .pending ? rig.inputs.isEmpty : !rig.inputs.isEmpty
                }, interact: { _, snapshot, history in
                    if !history.isEmpty && scenario != .pending {
                        return Rig.result(snapshot, .finished("Toolbar opened"), .succeeded)
                    }
                    return Rig.result(snapshot, .action(scenario == .swipe ? .swipe(.up) : tap, reason: "Test"),
                                      history.isEmpty ? .none : .succeeded,
                                      scenario == .dialog ? .dialog : .foregroundApp)
                })
            func run() async throws {
                _ = try await runner.run(goal: "Read the title", onProgress: { _ in }, onStep: { _ in })
            }
            if scenario == .toolbar { try await run() }
            else { try await T.rejects { try await run() } }
            let expected = scenario == .toolbar || scenario == .pending ? [tap] : []
            try T.expect(rig.inputs == expected, "Unexpected input on moving screen")
            try T.expect((grants > 0) == (scenario == .toolbar || scenario == .moved),
                         "Unsafe motion exception requested")
        }
    }

    static func freshness() async throws {
        let a = try portrait(after: .now, source: "fixture", shade: 0)
        let b = try portrait(after: .now, source: "fixture", shade: 0, changedTarget: true)
        try T.expect(PhoneScreenComparison.sameScreen(a.cgImage, b.cgImage), "The small patch must not change the entire scene")
        try T.expect(!PhoneScreenComparison.targetMatches(a.cgImage, b.cgImage, .tap(0.5,0.5)) &&
                     PhoneScreenComparison.targetMatches(a.cgImage, b.cgImage, .tap(0.2,0.2)), "Local target invalidation failed")
        let stale = Rig("SR1", [[]])
        stale.model = { [weak stale] snapshot, _ in
            if stale?.prompts.count == 1 {
                stale?.invalidate?()
                try await Task.sleep(for: .seconds(5))
                return Rig.result(snapshot, .action(.tap(0.1,0.1), reason: "Stale response"))
            }
            return Rig.result(snapshot, .finished("Verified"))
        }
        _ = try await stale.run()
        try T.expect(stale.metrics.staleDecisions == 1 && stale.inputs.isEmpty, "Transient change did not invalidate inference")
        let wrong = Rig()
        wrong.frameSource = "another-phone"
        try await T.rejects { _ = try await wrong.run() }
        try T.expect(wrong.inputs.isEmpty && wrong.prompts.isEmpty, "Wrong initial phone was observed")
        let moved = Rig()
        moved.veto = true
        try await T.rejects { _ = try await moved.run() }
        try T.expect(moved.inputs.isEmpty, "A moved target was tapped")
        for reconnect in [true, false] {
            let changed = Rig("SR1", [[]])
            changed.model = { [weak changed] snapshot, _ in
                guard let changed else { throw T.Failure.injected }
                let route = changed.route
                changed.route = .init(deviceID: route.deviceID, physicalID: route.physicalID, sourceID: route.sourceID,
                    stream: reconnect ? route.stream : UUID(), connection: reconnect ? UUID() : route.connection)
                return Rig.result(snapshot, .action(.tap(0.25,0.51), reason: "Late control"), app: "Settings")
            }
            try await T.rejects { _ = try await changed.run() }
            try T.expect(changed.inputs.isEmpty, "A decision survived a session change")
        }
    }

    static func concurrency() async throws {
        let a = Rig("SR1", [about])
        let b = Rig("SR2", [grid(), []])
        let slow = Task { try await a.run() }
        try await T.until { a.inputs.count == 1 }
        _ = try await b.run()
        try T.expect(a.active && !b.active && b.inputs.count == 1 && a.inputs == [.press(.assistiveTouch)], "Phones blocked or crossed")
        slow.cancel()
        do { _ = try await slow.value; throw T.Failure.assertion("Cancelled run completed") } catch is CancellationError {}
        try T.expect(!a.active && a.invalidate == nil, "Capture remained active after cancellation")
    }

    /// Real Vision inference over rendered text. The synthetic images contain no user data.
    static func renderedNavigation() async throws {
        let route = PhoneControlRoute(deviceID: "test", physicalID: "USB", sourceID: "screen", stream: UUID(), connection: UUID())
        guard let intent = PhoneNavigation.Intent("open TikTok") else { throw T.Failure.assertion("No launch route") }
        let controller = PhoneNavigation(intent: intent, route: route)
        let reader = PhoneAppIntrospector.TextReader()
        let screens: [[(String,Int,Int)]] = [
            [("About",264,118),("Name",60,250),("iOS Version",60,360),("Model Name",60,470),
             ("Model Number",60,580),("Serial Number",60,690)],
            [("Custom",110,430),("Device",385,430),("Gestures",235,620),("Home",255,807)],
            [("Notes",60,340),("TikTok",200,340),("Clock",346,340),("Maps",486,340),("Search",250,1060)]
        ]
        var pending: PhoneVisionStep?
        for (i, labels) in screens.enumerated() {
            let ctx = CGContext(data: nil, width: 600, height: 1280, bitsPerComponent: 8, bytesPerRow: 2400,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 1280))
            for (name,x,y) in labels {
                let text = NSAttributedString(string: name, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 26, nil)])
                ctx.textPosition = CGPoint(x: x, y: 1280-y)
                CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
            }
            let image = ctx.makeImage()!
            let data = NSMutableData()
            let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(output, image, nil)
            try T.expect(CGImageDestinationFinalize(output), "Could not encode navigation screen")
            let frame = PhoneScreenFrame(id: UUID(), capturedAt: Date(), pixelWidth: 600, pixelHeight: 1280,
                jpegData: data as Data, cgImage: image, sourceID: route.sourceID)
            let words = await reader.read(frame)
            let snapshot = PhoneAppSnapshot(frame: frame, text: PhoneAppIntrospector.textRegions(words))
            guard let result = try await controller.propose(snapshot, pending: pending), case .action(let action, _) = result.decision else {
                throw T.Failure.assertion("Unrecognized synthetic screen \(i) using \(words.map(\.text))")
            }
            switch (i,action) {
            case (0,.press(.assistiveTouch)): break
            case (1,.tap(let x,let y)) where (0.42...0.6).contains(x) && (0.57...0.68).contains(y): break
            case (2,.tap(let x,let y)) where (0.3...0.47).contains(x) && (0.15...0.26).contains(y): break
            default: throw T.Failure.assertion("Wrong input \(action) for rendered navigation screen \(i)")
            }
            pending = .init(id: UUID(), number: i+1, action: "Test", detail: "", capturedAt: frame.capturedAt, input: action,
                            pageState: result.observation.state.rawValue)
        }
        print("Rendered navigation test passed with local Vision OCR on About, AssistiveTouch and Home.")
    }

    static func validation() async throws {
        let frame = try T.frame(after: Date())
        let observation: [String: Any] = ["state":"foregroundApp", "appCardsVisible":false, "evidence":"Visible TikTok tab bar"]
        let data = try JSONSerialization.data(withJSONObject: ["screen": observation,
            "decision":["kind":"finished","reason":"TikTok is open."], "previousEffect":"none", "effectEvidence":"None",
            "expectedChange":"", "foregroundAppName":"TikTok"])
        let decoded = try PhoneInteractionDecision.decode(data, goal:"open TikTok", frame:frame)
        try T.expect(decoded.foregroundAppName == "TikTok", "Lost foreground identity")
        let app = Rig("SR1", [grid("TikTok Studio")])
        app.model = { snapshot, _ in Rig.result(snapshot, .needsInput("Ambiguous"), .none, .home) }
        try await T.rejects { _ = try await app.run() }
        try T.expect(app.inputs.isEmpty, "Partial icon match")
        try T.expect(PhoneNavigation.Intent("open the document") == nil && PhoneNavigation.Intent("open https://example.org") == nil,
                     "Navigation intercepted a non-app request")
    }

    /// Identical observation and model delay on both paths. This measures controller
    /// overhead and avoided model turns, never actual iOS or Skydive latency.
    static func benchmark() async throws {
        for count in [1, 4] {
            for baseline in [true, false] {
                var elapsed: [Double] = [], verified: [Double] = []
                var calls = 0
                let trials = 10
                for _ in 0..<trials {
                    let rigs = (0..<count).map { Rig("fixture-\($0)") }
                    for rig in rigs {
                        rig.baseline = baseline
                        rig.captureDelay = 10
                        rig.modelDelay = 50
                        rig.model = { snapshot, prior in
                            switch prior.count {
                            case 0: return Rig.result(snapshot, .action(.press(.assistiveTouch), reason: "Open menu"), app: "Settings")
                            case 1: return Rig.result(snapshot, .action(.tap(0.51,0.64), reason: "Home"), .succeeded, .assistiveTouch)
                            case 2: return Rig.result(snapshot, .action(.tap(0.38,0.24), reason: "App icon"), .succeeded, .home)
                            default: return Rig.result(snapshot, .finished("TikTok visible"), .succeeded)
                            }
                        }
                    }
                    let tasks = rigs.map { rig in Task { try await rig.run() } }
                    for task in tasks { _ = try await task.value }
                    for rig in rigs {
                        try T.expect(rig.inputs.count == 3 && rig.checkpoints.last?.status == .completed, "Benchmark missed the objective")
                        elapsed.append(rig.metrics.elapsedSeconds)
                        guard let first = rig.metrics.firstVerifiedInputSeconds else { throw T.Failure.assertion("No verified input") }
                        verified.append(first)
                        calls += rig.prompts.count
                    }
                }
                func ms(_ values: [Double], _ p: Double) -> Int {
                    Int((values.sorted()[Int(ceil(Double(values.count)*p))-1]*1000).rounded())
                }
                print("synthetic \(baseline ? "model-only" : "local+model") phones=\(count) completed=\(elapsed.count)/\(trials*count) calls/run=\(calls/elapsed.count) firstVerifiedP50ms=\(ms(verified, 0.5)) endP50ms=\(ms(elapsed, 0.5)) endP95ms=\(ms(elapsed, 0.95))")
            }
        }
    }
}
