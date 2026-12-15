import Foundation
import SwiftData

/// Keep draft selections independent of the phone's saved preferences.
enum PhonePersonaChoice: Hashable {
    case assigned, withoutPersona, specific(PersistentIdentifier)

    enum Resolution: Equatable {
        case use(PersonaProfile), withoutPersona, needsChoice

        var profile: PersonaProfile? {
            if case .use(let value) = self { return value }
            return nil
        }
    }

    @MainActor func resolve(for device: Device, among personas: [Persona]) -> Resolution {
        switch self {
        case .withoutPersona: return .withoutPersona
        case .specific(let id):
            guard let profile = personas.first(where: { $0.isLive && $0.persistentModelID == id })?.taskProfile
            else { return .needsChoice }
            return .use(profile)
        case .assigned:
            let profiles = personas.filter { $0.isLive && $0.device == device }.compactMap(\.taskProfile)
            guard profiles.count == 1, let only = profiles.first else { return .needsChoice }
            return .use(only)
        }
    }
}

/// A group shares a goal. Each session observes its own screen,
/// produces its own inputs and persists its own checkpoints.
@MainActor
struct PhoneGroupRun {
    let requests: [String: UUID]
    let skipped: [String: String]

    init(prompt: String, targets: [String: DevicePromptSession], persona: PersonaProfile? = nil,
         profiles: [String: PersonaProfile] = [:]) {
        let goal = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var requests: [String: UUID] = [:]
        var skipped: [String: String] = [:]
        for (identifier, session) in targets {
            if goal.isEmpty || goal.count > DevicePromptPlanner.maximumPromptLength {
                skipped[identifier] = "Enter a request of up to \(DevicePromptPlanner.maximumPromptLength) characters."
            } else if let id = session.submitGroupPrompt(goal, persona: profiles[identifier] ?? persona) {
                requests[identifier] = id
            } else {
                skipped[identifier] = session.groupUnavailableReason ?? "Could not start this phone."
            }
        }
        self.requests = requests
        self.skipped = skipped
    }

    struct Progress {
        var running = 0
        var completed = 0
        var stopped = 0
        var needsAttention = 0
    }

    func progress(in sessions: [String: DevicePromptSession]) -> Progress {
        var result = Progress()
        for (identifier, id) in requests {
            switch sessions[identifier]?.entries.last(where: { $0.id == id })?.status {
            case .planning, .running: result.running += 1
            case .completed: result.completed += 1
            case .cancelled: result.stopped += 1
            default: result.needsAttention += 1
            }
        }
        return result
    }

    func stop(in sessions: [String: DevicePromptSession]) {
        for (identifier, id) in requests {
            guard let session = sessions[identifier], session.activeEntry?.id == id else { continue }
            session.cancel()
        }
    }
}
