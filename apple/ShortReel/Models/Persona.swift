import Foundation
import SwiftData

/// Value captured at submission. Account identifiers, raw notes and device
/// bindings never travel with a general Agent request.
struct PersonaProfile: Codable, Equatable, Sendable {
    let category: String
    let description: String

    var reference: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

@Model
final class Persona {
    // Retain the old stored properties so existing SwiftData records and
    // relationships survive. New profiles have no account or network.
    var handle: String
    var displayName: String
    var deviceName: String
    var narrative: String
    var personalityBrief: String = ""
    var isActive: Bool
    var createdAt: Date
    var networkRawValue: String = ""

    @Relationship(deleteRule: .cascade, inverse: \SocialLink.persona)
    var socialLinks: [SocialLink] = []

    @Relationship(deleteRule: .cascade, inverse: \TimelineEvent.persona)
    var events: [TimelineEvent] = []

    var farm: Farm?

    var device: Device?

    init(
        displayName: String,
        deviceName: String = "",
        narrative: String = "",
        isActive: Bool = true,
        createdAt: Date = .now
    ) {
        self.handle = ""
        self.displayName = displayName
        self.deviceName = deviceName
        self.narrative = narrative
        self.isActive = isActive
        self.createdAt = createdAt
    }

    var label: String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled persona" : name
    }

    var taskProfile: PersonaProfile? {
        let category = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isActive, !category.isEmpty else { return nil }
        return PersonaProfile(category: category, description: narrative.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Older profiles could have one handle or several platform links. Never
    /// borrow an account from another platform or guess between multiple links.
    func previousHandle(for platform: Platform) -> String? {
        if networkRawValue == platform.rawValue, !handle.isEmpty { return handle }
        let matches = socialLinks.filter { $0.platform == platform && !$0.handle.isEmpty }
        return matches.count == 1 ? matches[0].handle : nil
    }

    var boundDeviceName: String {
        guard let device, device.isLive else { return "" }
        return device.name
    }

    var initials: String {
        displayName
            .split(separator: " ")
            .prefix(2)
            .compactMap(\.first)
            .map(String.init)
            .joined()
            .uppercased()
    }
}

enum LegacySamplePersonaCleanup {
    @MainActor
    static func remove(in context: ModelContext) throws {
        let sampleNames = [
            "maya.shoots": "Maya Chen",
            "dre.wears": "Andre Wilson",
            "priya.eats": "Priya Nair",
        ]
        let personas = try context.fetch(FetchDescriptor<Persona>())
        let samples = personas.filter { sampleNames[$0.handle] == $0.displayName }
        let sampleIDs = Set(samples.map(\.persistentModelID))
        for plan in try context.fetch(FetchDescriptor<WarmUpPlan>()) {
            if let persona = plan.persona, sampleIDs.contains(persona.persistentModelID) {
                context.delete(plan)
            }
        }
        for persona in samples {
            context.delete(persona)
        }
        try context.save()
    }
}
