import Foundation
import SwiftData

@Model
final class WarmUpPlan {
    var platform: Platform
    /// Scoped to this persona and platform. Older plans inherit their
    /// matching legacy account until a handle is saved on the plan.
    var accountHandle: String?
    var niche: String
    var startDate: Date
    var lastSessionMinutes: Int
    var lastItemsToView: Int
    var postInstructions: String = ""
    var lastDailySessionAt: Date?
    var persona: Persona?

    init(
        platform: Platform,
        niche: String = "",
        startDate: Date = .now,
        lastSessionMinutes: Int = 20,
        lastItemsToView: Int = 10,
        persona: Persona? = nil
    ) {
        self.platform = platform
        self.niche = niche
        self.startDate = startDate
        self.lastSessionMinutes = lastSessionMinutes
        self.lastItemsToView = lastItemsToView
        self.persona = persona
    }

    static func handles(in plans: [WarmUpPlan], for persona: Persona, platform: Platform) -> [String] {
        var handles = plans.filter { $0.persona == persona && $0.platform == platform }.compactMap(\.accountHandle)
        if let previous = persona.previousHandle(for: platform) { handles.append(previous) }
        var seen = Set<String>()
        return handles.map(normalize).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.sorted()
    }

    static func matching(in plans: [WarmUpPlan], for persona: Persona, platform: Platform, handle: String) -> WarmUpPlan? {
        let expected = normalize(handle).lowercased()
        guard !expected.isEmpty else { return nil }
        return plans.first { plan in
            guard plan.persona == persona, plan.platform == platform,
                  let account = plan.accountHandle ?? persona.previousHandle(for: platform) else { return false }
            return normalize(account).lowercased() == expected
        }
    }

    private static func normalize(_ handle: String) -> String {
        String(handle.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" }))
    }

    var dayIndex: Int {
        max(Calendar.current.dateComponents([.day], from: startDate, to: .now).day ?? 0, 0) + 1
    }

    var dailySessionQueuedToday: Bool {
        lastDailySessionAt.map { Calendar.current.isDateInToday($0) } ?? false
    }

    var currentPhaseIndex: Int {
        WarmUpPlaybook.phaseIndex(for: platform, day: dayIndex)
    }
}
