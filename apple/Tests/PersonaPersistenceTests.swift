import Foundation
import SwiftData

@main
struct PersonaPersistenceTests {
    @MainActor
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([Persona.self, Device.self, SocialLink.self, TimelineEvent.self, Farm.self, WarmUpPlan.self])
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("test.store"))
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let device = Device(name: "Real phone", modelName: "iPhone", transport: .bluetoothHID, identifier: "test-phone")
        context.insert(device)
        let real = Persona(displayName: "Real Creator", narrative: "Real persona")
        real.handle = "real.creator"
        real.networkRawValue = Platform.tikTok.rawValue
        context.insert(real)
        real.personalityBrief = "Curious creator with a dry sense of humor."
        real.device = device
        let customized = Persona(displayName: "Custom Creator", narrative: "Customized")
        customized.handle = "maya.shoots"
        context.insert(customized)
        for (handle, name) in [("maya.shoots", "Maya Chen"), ("dre.wears", "Andre Wilson"), ("priya.eats", "Priya Nair")] {
            let sample = Persona(displayName: name, narrative: "Sample")
            sample.handle = handle
            context.insert(sample)
            sample.device = device
            let link = SocialLink(platform: .instagram, profileURL: URL(string: "https://example.com/profile")!, handle: handle, persona: sample)
            context.insert(link)
            sample.socialLinks = [link]
            let event = TimelineEvent(kind: .like, detail: "Sample", platform: .instagram, persona: sample)
            context.insert(event)
            sample.events = [event]
            context.insert(WarmUpPlan(platform: .instagram, persona: sample))
        }
        context.insert(WarmUpPlan(platform: .tikTok, persona: real))
        try context.save()
        try LegacySamplePersonaCleanup.remove(in: context)

        let reader = ModelContext(container)
        let remaining = try reader.fetch(FetchDescriptor<Persona>())
        precondition(Set(remaining.map(\.displayName)) == ["Real Creator", "Custom Creator"])
        let savedReal = remaining.first { $0.handle == "real.creator" }!
        precondition(savedReal.previousHandle(for: .tikTok) == "real.creator")
        precondition(savedReal.previousHandle(for: .youtube) == nil && savedReal.label == "Real Creator")
        precondition(savedReal.personalityBrief == "Curious creator with a dry sense of humor.")
        precondition(savedReal.boundDeviceName == "Real phone")
        let deviceCount = try reader.fetchCount(FetchDescriptor<Device>())
        let linkCount = try reader.fetchCount(FetchDescriptor<SocialLink>())
        let eventCount = try reader.fetchCount(FetchDescriptor<TimelineEvent>())
        let plans = try reader.fetch(FetchDescriptor<WarmUpPlan>())
        precondition(deviceCount == 1 && linkCount == 0 && eventCount == 0)
        precondition(plans.count == 1 && plans.first?.persona?.handle == "real.creator")

        reader.insert(Persona(displayName: "Budget-conscious commuter"))
        let profile = Persona(displayName: "Night-shift nurse", narrative: "Prefers practical advice.")
        profile.personalityBrief = "Rough, unreviewed notes"
        reader.insert(profile)
        let snapshot = profile.taskProfile!
        precondition(profile.handle.isEmpty && profile.networkRawValue.isEmpty && profile.device == nil)
        precondition(snapshot.description == "Prefers practical advice.")
        profile.narrative = "New description"
        precondition(snapshot.description != profile.taskProfile?.description)
        profile.isActive = false
        precondition(profile.taskProfile == nil)
        profile.isActive = true
        let platforms: [Platform] = [.tikTok, .instagram, .youtube, .x]
        for platform in platforms {
            let plan = WarmUpPlan(platform: platform, persona: profile)
            plan.accountHandle = "example.\(platform.rawValue)"
            reader.insert(plan)
        }
        try reader.save()
        try LegacySamplePersonaCleanup.remove(in: reader)
        let check = ModelContext(container)
        let all = try check.fetch(FetchDescriptor<Persona>())
        precondition(all.count == 4)
        let categoryOnly = all.first { $0.displayName == "Budget-conscious commuter" }!
        precondition(categoryOnly.taskProfile == PersonaProfile(category: "Budget-conscious commuter", description: ""))
        precondition(categoryOnly.handle.isEmpty && categoryOnly.networkRawValue.isEmpty)
        precondition(categoryOnly.device == nil && categoryOnly.personalityBrief.isEmpty)
        let phone = all.first { $0.displayName == "Real Creator" }!.device!
        let assigned = PhonePersonaChoice.assigned
        precondition(assigned.resolve(for: phone, among: all).profile?.category == "Real Creator")
        precondition(assigned.resolve(for: phone, among: []) == .needsChoice)
        categoryOnly.device = phone
        precondition(assigned.resolve(for: phone, among: all) == .needsChoice)
        let explicit = PhonePersonaChoice.specific(categoryOnly.persistentModelID)
        precondition(explicit.resolve(for: phone, among: all).profile == categoryOnly.taskProfile)
        categoryOnly.isActive = false
        precondition(explicit.resolve(for: phone, among: all) == .needsChoice)
        precondition(assigned.resolve(for: phone, among: all).profile?.category == "Real Creator")
        precondition(PhonePersonaChoice.withoutPersona.resolve(for: phone, among: all) == .withoutPersona)
        let restored = all.first { $0.displayName == "Night-shift nurse" }!
        precondition(restored.networkRawValue.isEmpty && restored.handle.isEmpty)
        precondition(restored.taskProfile?.description == "New description")
        precondition(restored.personalityBrief == "Rough, unreviewed notes")
        let restoredPlans = try check.fetch(FetchDescriptor<WarmUpPlan>()).filter { $0.persona == restored }
        precondition(restoredPlans.count == 4 && restoredPlans.allSatisfy {
            $0.accountHandle == "example.\($0.platform.rawValue)" && restored.previousHandle(for: $0.platform) == nil
        })
        print("Persona persistence tests passed (category only, legacy accounts, cleanup, profile snapshot, device preservation, per-platform handles)")
    }
}
