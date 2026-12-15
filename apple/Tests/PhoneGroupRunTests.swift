import Foundation

@main @MainActor
enum PhoneGroupRunTests {
    typealias T = TransactionTestSupport

    static func main() async throws {
        try await simultaneousIndependentDecisions()
        try await personaScope()
        try await individualProfiles()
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
