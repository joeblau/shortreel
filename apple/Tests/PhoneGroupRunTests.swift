import Foundation

@main @MainActor
enum PhoneGroupRunTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        try await simultaneousIndependentDecisions()
        try await personaScope()
        try await individualProfiles()
        try await personaViewing()
        try await indexedPlayers()
        try await advancePreflight()
        try await concurrentPlayerRecovery()
        try await incompleteViewing()
        try await viewingEvidence()
        try await cancelViewing()
        try await stopIsScopedToOriginalRequests()
        try await partialFailureAndReview()
        try await unavailableAndDuplicateTargets()
        print("Phone group tests passed (concurrent observation, separate actions, journals, stop isolation, review and readiness)")
    }

    @MainActor final class Phone {
        let id: String
        let x: Double
        var gate: T.Gate?
        var blocked: String?
        var failAfterTap = false
        var goals = [String]()
        var profiles = [PersonaProfile?]()
        var actions = [PhonePromptAction]()
        var frames = Set<UUID>()

        init(_ id: String, x: Double) {
            self.id = id
            self.x = x
        }

        func session(directory: URL? = nil) -> DevicePromptSession {
            let runner = PhoneVisualRunner(capture: { after in
                if self.failAfterTap && !self.actions.isEmpty { throw CocoaError(.fileReadUnknown) }
                let frame = try T.frame(after: after, source: self.id, shade: self.actions.count)
                self.frames.insert(frame.id)
                return frame
            }, decide: { _, _, _ in throw T.Failure.assertion("Unexpected workflow") },
            perform: { self.actions.append($0) }, blockedReason: { self.blocked },
            introspect: { frame in
                .init(frame: frame, accessibility: .init(bundleID: "fixture." + self.id, tree: "Open"))
            }, interact: { goal, snapshot, history in
                guard snapshot.frame.sourceID == self.id, self.frames.contains(snapshot.frame.id),
                      snapshot.accessibility?.bundleID == "fixture." + self.id,
                      history.allSatisfy({ $0.beforeFrame?.sourceID == self.id && $0.afterFrame?.sourceID == self.id }) else {
                    throw T.Failure.assertion("Mixed screen evidence")
                }
                self.profiles.append(snapshot.persona)
                if history.isEmpty {
                    self.goals.append(goal)
                    if let gate = self.gate { await gate.wait() }
                }
                let first = history.isEmpty
                return .init(frameID: snapshot.frame.id,
                    observation: .init(state: .foregroundApp, appCardsVisible: false, evidence: "Fixture"),
                    decision: first ? .action(.tap(self.x, 0.4), reason: "Open") : .finished("Opened on " + self.id),
                    previousEffect: first ? .none : .succeeded, effectEvidence: "Result on " + self.id,
                    expectedChange: first ? "New screen" : "")
            })
            return DevicePromptSession(deviceName: "iPhone", journal: directory.map { DeviceRunJournal(deviceIdentifier: id, directory: $0) },
                blockedReason: { self.blocked }, visualRunner: runner)
        }
    }

    static func simultaneousIndependentDecisions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let phones = (1...4).map { Phone("screen-\($0)", x: Double($0) / 5) }
        let sessions = Dictionary(uniqueKeysWithValues: phones.map { ($0.id, $0.session(directory: directory)) })
        for phone in phones {
            phone.gate = T.Gate()
            sessions[phone.id]?.draft = "private draft " + phone.id
        }
        let group = PhoneGroupRun(prompt: "  Open Files  ", targets: sessions)
        try await T.until { phones.allSatisfy { $0.gate?.waiting == true } }
        try T.expect(group.progress(in: sessions).running == 4 && Set(group.requests.values).count == 4,
                     "Each phone must reach its own model before any is released")
        for phone in phones.dropFirst() { phone.gate?.release() }
        try await T.until { group.progress(in: sessions).completed == 3 }
        try T.expect(phones[0].actions.isEmpty, "A busy phone received another phone's input")
        phones[0].gate?.release()
        try await T.until { group.progress(in: sessions).completed == 4 }
        for phone in phones {
            let session = sessions[phone.id]!
            let saved = try DeviceRunJournal(deviceIdentifier: phone.id, directory: directory).load()
            try T.expect(phone.goals == ["Open Files"] && phone.actions == [.tap(phone.x, 0.4)], "Input was mirrored")
            try T.expect(session.draft == "private draft " + phone.id, "Group replaced a local draft")
            try T.expect(saved.count == 1 && saved[0].id == group.requests[phone.id] && saved[0].message == "Opened on " + phone.id,
                         "Cross-device journal collision")
            let step = session.entries.first?.steps.first
            try T.expect(step?.observedEffect?.contains(phone.id) == true && step?.beforeFrame == nil && step?.afterFrame == nil,
                         "Transcript must keep evidence without pinning images")
        }
        let now = Date()
        try T.expect(SemanticIfCaptureRecord.run(startedAt: now, script: nil, workflow: nil) !=
                     SemanticIfCaptureRecord.run(startedAt: now, script: nil, workflow: nil), "Concurrent capture directories collide")
    }

    static func personaScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = Phone("A", x: 0.2), b = Phone("B", x: 0.7)
        let first = a.session(directory: directory), second = b.session(directory: directory)
        let sessions = [a.id: first, b.id: second]
        let persona = Persona(displayName: "Commuter", narrative: "Prefers routes with fewer transfers.")
        persona.handle = "legacy.account"
        persona.networkRawValue = "instagram"
        persona.personalityBrief = "Draft material stays private"
        let profile = persona.taskProfile!
        a.gate = T.Gate()
        let group = PhoneGroupRun(prompt: "Find a route", targets: sessions, persona: profile)
        try await T.until { a.gate?.waiting == true && !second.isRunning }
        persona.narrative = "Prefers the shortest journey."
        a.gate?.release()
        try await T.until { !first.isRunning }
        try T.expect(group.progress(in: sessions).completed == 2 &&
            a.profiles == [profile, profile] && b.profiles == [profile, profile], "Profile changed mid-run")
        try T.expect(a.goals == ["Find a route"] && b.goals == a.goals, "Persona changed the actual goal")
        let entries = try DeviceRunJournal(deviceIdentifier: a.id, directory: directory).load()
        try T.expect(entries.first?.persona == profile, "Journal lost task context")
        var snapshot = PhoneAppSnapshot(frame: try T.frame(after: Date()))
        snapshot.persona = profile
        let prompt = PhoneInteractionDecision.prompt(goal: "Find a route", snapshot: snapshot, history: [])
        try T.expect(prompt.contains("Commuter") && prompt.contains("fewer transfers") &&
            !prompt.contains("legacy.account") && !prompt.contains("instagram") &&
            !prompt.contains("Draft material") && !snapshot.evidence.contains("Commuter"),
            "Persona leaked account fields, notes or contaminated screen evidence")
        a.gate = nil
        first.draft = "Next request"
        first.submit(persona: persona.taskProfile)
        second.draft = "No persona"
        second.submit()
        try await T.until { !first.isRunning && !second.isRunning }
        try T.expect(a.profiles.suffix(2).allSatisfy { $0 == persona.taskProfile } &&
            b.profiles.suffix(2).allSatisfy { $0 == nil }, "Single-phone tasks inherited the group profile")
    }

    static func individualProfiles() async throws {
        let phones = [Phone("train", x: 0.2), Phone("bike", x: 0.7), Phone("other", x: 0.5)]
        let sessions = Dictionary(uniqueKeysWithValues: phones.map { ($0.id, $0.session()) })
        let train = PersonaProfile(category: "Rail commuter", description: "Prefers fewer transfers")
        let bike = PersonaProfile(category: "Cyclist", description: "Prefers protected lanes")
        let goal = "Choose a route based on your interests"
        let group = PhoneGroupRun(prompt: goal, targets: sessions, profiles: ["bike": bike, "train": train])
        try await T.until { group.progress(in: sessions).completed == 3 }
        try T.expect(phones.allSatisfy { $0.goals == [goal] }, "Different objectives reached the phones")
        try T.expect(phones[0].profiles == [train, train] && phones[1].profiles == [bike, bike] &&
                     phones[2].profiles == [nil, nil], "Profiles crossed phones or changed between turns")
    }

    static let earlyStop = "TikTok is open on an art video. I can navigate videos, but this interface doesn’t support timed viewing pauses, so I can’t reliably complete the requested task."

    static func reply(_ frame: PhoneScreenFrame, _ kind: String, _ surface: String, _ message: String = "",
                      seconds: Double? = nil, actions: [[String: Any]] = []) throws -> PhoneInteractionDecision {
        var fields: [String: Any] = ["kind": kind, "surface": surface, "actions": actions, "message": message]
        fields["seconds"] = seconds
        return try PhoneInteractionDecision.decode(JSONSerialization.data(withJSONObject: fields),
                                                   goal: "Watch videos", frame: frame)
    }

    static func personaViewing() async throws {
        let profiles = ["SR1": PersonaProfile(category: "Drawing", description: "Art tutorials"),
                        "SR2": PersonaProfile(category: "Trader", description: "Market news")]
        let goal = "Watch two TikTok videos for 0.25 seconds each."
        var sessions = [String: DevicePromptSession]()
        var inputs = [String: [PhonePromptAction]]()
        var turns = [String: Int]()
        for (id, profile) in profiles {
            let topic = id == "SR1" ? "watercolor" : "market news"
            let runner = PhoneVisualRunner(capture: { after in
                try T.frame(after: after, source: id, shade: turns[id, default: 0])
            }, decide: { _,_,_ in throw T.Failure.injected },
            perform: { inputs[id, default: []].append($0) }, blockedReason: { nil }, fastDirectLoop: true,
            interact: { request, snapshot, history in
                let frame = snapshot.frame
                try T.expect(frame.sourceID == id && snapshot.persona == profile && goal == request, "Context crossed phones")
                let index = turns[id, default: 0]
                turns[id] = index + 1
                let prompt = PhoneInteractionDecision.prompt(goal: request, snapshot: snapshot,
                                                             history: history, warmTurn: index > 0)
                if id == "SR1", index == 0 { return try reply(frame, "done", "playingVideo", earlyStop) }
                switch index - (id == "SR1" ? 1 : 0) {
                case 0:
                    try T.expect(prompt.contains("First use in-app search"), "Lost search requirement")
                    return try reply(frame, "act", "appSearch", actions: [
                        ["kind":"typeText", "text":topic], ["kind":"press", "key":"enter"]])
                case 1:
                    try T.expect(prompt.contains("Query entered"), "Query was lost")
                    return try reply(frame, "act", "searchResults", actions: [["kind":"tap","x":0.3,"y":0.35]])
                case 2, 3:
                    try T.expect(prompt.contains("In-app search verified") && prompt.contains("0 of 2"), "Lost search progress")
                    return try clip(frame, .tikTok, "\(topic) part 1", seconds: 5)
                case 4, 5:
                    try T.expect(prompt.contains("1 of 2") && history.last?.input == .swipe(.up),
                                 "The next clip needed an extra model turn or skipped verification")
                    return try clip(frame, .tikTok, "\(topic) part 2")
                default:
                    try T.expect(prompt.contains("2 of 2") && prompt.contains("requirement met"), "Missed second item")
                    return try reply(frame, "done", "playingVideo", "Watched two videos.")
                }
            })
            sessions[id] = DevicePromptSession(deviceName: id, blockedReason: { nil }, visualRunner: runner)
        }
        let start = ContinuousClock.now
        let group = PhoneGroupRun(prompt: goal, targets: sessions, profiles: profiles)
        try await T.until { sessions.values.allSatisfy { !$0.isRunning } }
        try T.expect(start.duration(to: .now) >= .milliseconds(500), "The Agent skipped the native timer")
        try T.expect(group.progress(in: sessions).completed == 2 && turns["SR1"] == 8 && turns["SR2"] == 7,
                     "One early reply ended a phone or interfered with the other")
        for (id, topic) in [("SR1","watercolor"), ("SR2","market news")] {
            try T.expect(inputs[id] == [.typeText(topic), .press(.enter), .tap(0.3,0.35), .swipe(.up)],
                         "Crossed queries or emitted input during viewing")
        }
    }

    static func clip(_ frame: PhoneScreenFrame, _ player: PhoneInteractionIndex, _ title: String,
                     seconds: Double? = nil, progress: Double? = nil, relevant: Bool = true) throws -> PhoneInteractionDecision {
        let payload: [String: Any] = [
            "frameID": frame.id.uuidString, "surface": player.rawValue, "kind": "view", "actions": [],
            "video": ["creator": "@tutorials", "caption": title, "relevant": relevant,
                      "progress": progress.map { $0 as Any } ?? NSNull()],
            "seconds": seconds.map { $0 as Any } ?? NSNull(), "thought": NSNull(), "message": NSNull()
        ]
        return try PhoneInteractionDecision.decode(JSONSerialization.data(withJSONObject: payload),
                                                   goal: "Watch videos", frame: frame)
    }

    static func indexedPlayers() async throws {
        let frame = try T.frame(after: .now)
        let a = try T.frame(after: frame.capturedAt + 3, shade: 1)
        let b = try T.frame(after: a.capturedAt + 3, shade: 2)
        let c = try T.frame(after: b.capturedAt + 3, shade: 3)
        let d = try T.frame(after: c.capturedAt + 3, shade: 1)
        for player in PhoneInteractionIndex.allCases {
            let first = try clip(frame, player, "Art | part 1")
            try T.expect(first.foregroundAppName == player.appName && first.player == player &&
                         PhoneInteractionDecision.instructions.contains(player.rawValue), "Missing player mapping")
            var viewing = PhoneViewingRun(goal: "Watch 2 videos for three seconds each", persona: nil)!
            try T.expect(try viewing.assess(first, frame: frame) == .watch(3), "Missing requested duration")
            let check = try clip(a, player, "Art | part 1")
            try T.expect(try viewing.assess(check, frame: a) == .advance(.swipe(.up)), "Expected one local upward swipe")
            var skipping = viewing
            let offTopic = try clip(b, player, "Unrelated topic", relevant: false)
            try T.expect(try skipping.assess(offTopic, frame: b) == .advance(.swipe(.up)) && skipping.count == 1,
                         "An unrelated video counted toward the objective")
            try T.expect(try skipping.assess(clip(c, player, "Unrelated topic", relevant: false), frame: c) == .observeAgain,
                         "The same irrelevant clip authorized a second swipe")
            let duplicate = try clip(b, player, "Art | part 1")
            try T.expect(try viewing.assess(duplicate, frame: b) == .observeAgain, "Duplicate received a second swipe")
            let wrong = try clip(c, player == .youtube ? .instagram : .youtube, "Art | part 2")
            try T.expect(try viewing.assess(wrong, frame: c) == .observeAgain, "An app switch advanced viewing")
            let next = try clip(c, player, "Art | part 2")
            try T.expect(try viewing.assess(next, frame: c) == .watch(3), "A new caption under the same creator was ignored")
            let last = try clip(d, player, "Art | part 2")
            try T.expect(try viewing.assess(last, frame: d) == .observeAgain && viewing.count == 2,
                         "The last verified item triggered another swipe")
            let extra = try reply(d, "act", player.rawValue, actions: [["kind": "swipe", "direction": "up"]])
            try T.expect(try viewing.assess(extra, frame: d) == .observeAgain, "Accepted a swipe after finishing")
            var constrained = PhoneViewingRun(goal: "Watch two videos for 3 seconds each without swiping", persona: nil)!
            _ = try constrained.assess(first, frame: frame)
            try T.expect(try constrained.assess(check, frame: a) == .observeAgain, "Ignored an explicit gesture restriction")
        }
        var full = PhoneViewingRun(goal: "Watch two YouTube Shorts to completion", persona: nil)!
        _ = try full.assess(clip(frame, .youtube, "Winter", progress: 0.55), frame: frame)
        try T.expect(try full.assess(clip(a, .youtube, "Winter", progress: 0.94), frame: a) == .watch(3)
                     && full.count == 0, "A timer was mistaken for the end of a clip")
        try T.expect(try full.assess(clip(b, .youtube, "Winter", progress: 0.05), frame: b) == .advance(.swipe(.up))
                     && full.count == 1, "Missed the verified replay")
        try await T.rejects { _ = try clip(frame, .instagram, "Winter", progress: 1.5) }
    }

    static func advancePreflight() async throws {
        for veto in [false, true] {
            let route = PhoneControlRoute(deviceID: "local", physicalID: "test", sourceID: "Phone", stream: UUID(), connection: UUID())
            var turns = 0, inputs = [PhonePromptAction]()
            var watched: UUID?
            let control = PhoneVisualRunner.Control(route: { route }, watch: { frame, _ in watched = frame.id },
                unwatch: { watched = nil }, targetIsCurrent: { frame, _ in !veto && watched == frame.id })
            let runner = PhoneVisualRunner(capture: { try T.frame(after: $0, shade: turns) },
                decide: { _,_,_ in throw T.Failure.injected }, perform: { inputs.append($0) },
                blockedReason: { nil }, control: control, fastDirectLoop: true,
                introspect: { frame in
                    .init(frame: frame, text: [
                        .init(text: "@tutorials", x: 0.05, y: 0.72, width: 0.2, height: 0.03),
                        .init(text: "Drawing shapes", x: 0.05, y: 0.81, width: 0.3, height: 0.03)])
                }, interact: { _, shot, _ in
                    turns += 1
                    if turns == 5 { return try reply(shot.frame, "done", "instagramReel", "Watched two clips.") }
                    return try clip(shot.frame, .instagram, turns < 3 ? "Drawing shapes" : "Painting flowers")
                })
            let session = DevicePromptSession(deviceName: "local", blockedReason: { nil }, visualRunner: runner)
            let sessions = ["local": session]
            let group = PhoneGroupRun(prompt: "Watch 2 Reels for 0.25 seconds each", targets: sessions)
            try await T.until { !session.isRunning }
            try T.expect(inputs == (veto ? [] : [.swipe(.up)]) && group.progress(in: sessions).completed == (veto ? 0 : 1),
                         "Gesture bypassed preflight or failed on a verified moving player")
        }
    }

    static func concurrentPlayerRecovery() async throws {
        var sessions = [String: DevicePromptSession]()
        var checks = [String: Int]()
        var input = [String: [PhonePromptAction]]()
        var timers = [String: Int]()
        for id in ["A", "B"] {
            let route = PhoneControlRoute(deviceID: id, physicalID: id, sourceID: id, stream: UUID(), connection: UUID())
            var turns = 0
            let control = PhoneVisualRunner.Control(route: { route },
                watch: { _, invalidated in invalidated() },
                playerIsCurrent: { frame in
                    checks[id, default: 0] += 1
                    // A drops one check. B stays obstructed.
                    return frame.sourceID == id && id == "A" && checks[id] == 2
                })
            let runner = PhoneVisualRunner(capture: { after in
                try T.frame(after: after, source: id, shade: turns)
            }, decide: { _,_,_ in throw T.Failure.injected }, perform: { input[id, default: []].append($0) },
                blockedReason: { nil }, control: control, fastDirectLoop: true,
                introspect: { frame in
                    .init(frame: frame, text: [
                        .init(text: "@tutorials", x: 0.05, y: 0.72, width: 0.2, height: 0.03),
                        .init(text: "Drawing shapes", x: 0.05, y: 0.81, width: 0.3, height: 0.03)])
                }, interact: { _, shot, history in
                    turns += 1
                    try T.expect(shot.frame.sourceID == id && history.count == input[id, default: []].count,
                                 "A veto left an unsent swipe in history or changed phones")
                    if shot.viewingContext?.contains("requirement met") == true {
                        return try reply(shot.frame, "done", "tikTokVideo", "Watched two clips.")
                    }
                    if shot.viewingContext?.contains("Timer elapsed") != true { timers[id, default: 0] += 1 }
                    return try clip(shot.frame, .tikTok, history.isEmpty ? "Drawing shapes" : "Painting flowers")
                })
            sessions[id] = DevicePromptSession(deviceName: id, blockedReason: { nil }, visualRunner: runner)
        }
        let group = PhoneGroupRun(prompt: "Watch 2 TikTok videos for 0.25 seconds each", targets: sessions)
        try await T.until { sessions.values.allSatisfy { !$0.isRunning } }
        let progress = group.progress(in: sessions)
        try T.expect(progress.completed == 1 && progress.needsAttention == 1 && checks == ["A":2, "B":3],
                     "Preflight recovery was unbounded or leaked across phones")
        try T.expect(input["A"] == [.swipe(.up)] && input["B", default: []].isEmpty && timers == ["A":2, "B":1],
                     "A dropped check restarted the timer, duplicated a gesture or authorized the blocked phone")
        try T.expect(sessions["B"]?.entries.last?.message.contains("before swiping") == true,
                     "A player veto reported a transport failure")
    }

    static func incompleteViewing() async throws {
        var calls = 0
        let runner = PhoneVisualRunner(capture: { try T.frame(after: $0) },
            decide: { _,_,_ in throw T.Failure.injected }, perform: { _ in throw T.Failure.injected },
            blockedReason: { nil }, fastDirectLoop: true, interact: { _, shot, _ in
                calls += 1
                return try reply(shot.frame, "done", "playingVideo", earlyStop)
            })
        let session = DevicePromptSession(deviceName: "SR1", blockedReason: { nil }, visualRunner: runner)
        let sessions = ["SR1":session]
        let group = PhoneGroupRun(prompt: "Watch three TikTok videos for 10 seconds each", targets: sessions)
        try await T.until { !session.isRunning }
        let result = group.progress(in: sessions)
        try T.expect(calls == 3 && result.completed == 0 && result.needsAttention == 1 &&
                     session.entries.last?.message.contains("0 of 3") == true, "Reported a refusal as completed")
        try T.expect(PhoneViewingRun.reportsIncomplete(earlyStop), "Missed the screenshot's refusal")
    }

    static func viewingEvidence() async throws {
        let persona = PersonaProfile(category: "Drawing", description: "Art tutorials")
        for exempt in ["Open TikTok", "What's on screen?", "Swipe up", "Watch this video", "Browse the For You feed",
                       "Watch videos without searching", "Find a route", "Go home"] {
            try T.expect(PhoneViewingRun(goal: exempt, persona: persona) == nil, "Unexpected search for \(exempt)")
        }
        try T.expect(PhoneViewingRun(goal: "Find six videos", persona: nil) == nil, "Invented a persona")
        try T.expect(PhoneViewingRun(goal: "Find six videos", persona: persona)?.requiresSearch == true, "Implicit topic missed")
        let frame = try T.frame(after: .now)
        let source = frame.sourceID
        var search = PhoneViewingRun(goal: "Find drawing videos", persona: persona)!
        let done = try reply(frame, "done", "searchResults", "Done.")
        search.sent(.typeText("TikTok"), surface: nil)
        try T.expect(try search.assess(done, frame: frame) == .observeAgain && !search.searched,
                     "An app launch query was mistaken for a content search")
        search.sent(.typeText("watercolor"), surface: .appSearch)
        let typed = try reply(frame, "done", "appSearch", "Done.")
        try T.expect(try search.assess(typed, frame: frame) == .observeAgain && !search.searched,
                     "Typing alone completed the search")
        let results = try T.frame(after: frame.capturedAt, source: source, shade: 1)
        let found = try reply(results, "done", "searchResults", "Found watercolor videos.")
        try T.expect(try search.assess(found, frame: results) == .proceed && search.searched, "Results were ignored")
        var total = PhoneViewingRun(goal: "Watch videos for 1 minute total", persona: nil)!
        let viewing = try reply(frame, "view", "playingVideo", "@art | Painting water", seconds: 90)
        try T.expect(try total.assess(viewing, frame: frame) == .watch(60), "Total viewing time was ignored")
        let later = try T.frame(after: frame.capturedAt + 60, source: source, shade: 1)
        _ = try total.assess(try reply(later, "view", "playingVideo", "@art | Painting water", seconds: 90), frame: later)
        try T.expect(total.creditedSeconds == 60 && total.context.contains("requirement met"), "Lost total time")
        let watch = "Watch 2 videos for between 5 and 10 seconds each"
        var run = PhoneViewingRun(goal: watch, persona: nil)!
        let first = try reply(frame, "view", "playingVideo", "@art | Painting water", seconds: 2)
        try T.expect(try run.assess(first, frame: frame) == .watch(5), "Timer was clipped to a loading wait")
        let after = try T.frame(after: frame.capturedAt + 5, source: source, shade: 1)
        let wrong = try T.frame(after: frame.capturedAt + 5, source: "another-phone", shade: 1)
        try await T.rejects { _ = try run.assess(try reply(wrong, "view", "playingVideo", "@art | Painting water", seconds: 5), frame: wrong) }
        _ = try run.assess(try reply(after, "view", "playingVideo", "@art | Painting water", seconds: 5), frame: after)
        try T.expect(run.count == 1 && run.creditedSeconds == 5, "Failed to count one verified interval")
        let duplicate = try T.frame(after: after.capturedAt, source: source)
        _ = try run.assess(try reply(duplicate, "view", "playingVideo", "@art | Painting water", seconds: 5), frame: duplicate)
        try T.expect(run.count == 1, "Counted the same item twice")
        var stale = PhoneViewingRun(goal: watch, persona: nil)!
        _ = try stale.assess(first, frame: frame)
        let frozen = try T.frame(after: frame.capturedAt + 6, source: source)
        _ = try stale.assess(try reply(frozen, "view", "playingVideo", "@art | Painting water", seconds: 5), frame: frozen)
        _ = try stale.assess(try reply(after, "view", "playingVideo", "@other | New video", seconds: 5), frame: after)
        try T.expect(stale.count == 0, "A frozen or different video received credit")
        try await T.rejects { _ = try reply(frame, "view", "searchResults", "Creator | Clip", seconds: 10) }
        try await T.rejects { _ = try reply(frame, "wait", "foregroundApp", "Loading", seconds: 10) }
        try await T.rejects { _ = try reply(frame, "view", "playingVideo", "Creator | Clip", seconds: 10,
                                            actions: [["kind":"swipe","direction":"up"]]) }
    }

    static func cancelViewing() async throws {
        let runner = PhoneVisualRunner(capture: { try T.frame(after: $0) },
            decide: { _,_,_ in throw T.Failure.injected }, perform: { _ in throw T.Failure.injected },
            blockedReason: { nil }, fastDirectLoop: true, interact: { _, shot, _ in
                try reply(shot.frame, "view", "playingVideo", "Creator | Clip", seconds: 10)
            })
        let session = DevicePromptSession(deviceName: "SR1", blockedReason: { nil }, visualRunner: runner)
        let sessions = ["SR1":session]
        let group = PhoneGroupRun(prompt: "Watch this video for ten seconds", targets: sessions)
        try await T.until { session.activeEntry?.message.contains("Watching video") == true }
        group.stop(in: sessions)
        try await T.until { !session.isRunning }
        try T.expect(group.progress(in: sessions).stopped == 1, "A stopped timer completed")
    }

    static func stopIsScopedToOriginalRequests() async throws {
        let a = Phone("a", x: 0.1), b = Phone("b", x: 0.7), other = Phone("other", x: 0.5)
        a.gate = T.Gate()
        let first = a.session(), second = b.session(), independent = other.session()
        let all = ["a": first, "b": second, "other": independent]
        let group = PhoneGroupRun(prompt: "Open Files", targets: ["a": first, "b": second])
        try await T.until { a.gate?.waiting == true && !second.isRunning }
        b.gate = T.Gate()
        other.gate = T.Gate()
        second.draft = "Another job"; second.submit()
        independent.draft = "Unselected phone"; independent.submit()
        try await T.until { b.gate?.waiting == true && other.gate?.waiting == true }
        group.stop(in: all)
        try await T.until { !first.isRunning }
        try T.expect(second.isRunning && independent.isRunning, "Stopped a newer or unrelated request")
        a.gate?.release(); b.gate?.release(); other.gate?.release()
        try await T.until { !second.isRunning && !independent.isRunning }
        try T.expect(a.actions.isEmpty && b.actions.count == 2 && other.actions.count == 1, "Cancelled planner sent input")
        try T.expect(group.progress(in: all).stopped == 1 && group.progress(in: all).completed == 1, "Group lost its request IDs")
    }

    static func partialFailureAndReview() async throws {
        let a = Phone("a", x: 0.2), b = Phone("b", x: 0.8)
        a.failAfterTap = true
        let first = a.session(), second = b.session()
        let sessions = ["a": first, "b": second]
        let group = PhoneGroupRun(prompt: "Open", targets: sessions)
        try await T.until { !first.isRunning && !second.isRunning }
        try T.expect(first.hasUnreviewedRuns && group.progress(in: sessions).needsAttention == 1 &&
                     group.progress(in: sessions).completed == 1, "One failure affected another phone")
        let retry = PhoneGroupRun(prompt: "Next", targets: sessions)
        try await T.until { !second.isRunning }
        try T.expect(retry.skipped["a"] != nil && first.queuedCount == 0 && a.actions.count == 1 && b.actions.count == 2,
                     "Review gate was bypassed or blocked healthy phones")
    }

    static func unavailableAndDuplicateTargets() async throws {
        let a = Phone("a", x: 0.2), b = Phone("b", x: 0.8)
        b.blocked = "Offline"
        a.gate = T.Gate()
        let first = a.session(), second = b.session()
        let sessions = ["a": first, "alias": first, "b": second]
        for invalid in ["  ", String(repeating: "x", count: DevicePromptPlanner.maximumPromptLength + 1)] {
            try T.expect(PhoneGroupRun(prompt: invalid, targets: sessions).requests.isEmpty, "Invalid request started")
        }
        let group = PhoneGroupRun(prompt: "Open", targets: sessions)
        try await T.until { a.gate?.waiting == true }
        let again = PhoneGroupRun(prompt: "Repeat", targets: sessions)
        try T.expect(group.requests.count == 1 && group.skipped["b"] == "Offline" && again.requests.isEmpty &&
                     first.queuedCount == 0 && second.entries.isEmpty, "Offline or busy phones were queued")
        first.cancel()
        a.gate?.release()
        try await T.until { !first.isRunning }
        try T.expect(first.entries.count == 1 && a.actions.isEmpty, "Individual stop failed")
    }
}
