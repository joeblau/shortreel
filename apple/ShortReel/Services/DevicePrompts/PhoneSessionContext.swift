import Foundation

/// Persistent per-phone working context maintained across sequential steps,
/// consecutive user commands, thread rotations, and planner reconnects.
/// Live pixels always take precedence over stored context.
struct PhoneSessionContext: Codable, Equatable, Sendable {
    struct ContentItem: Codable, Equatable, Sendable {
        var platform: SocialMediaPlatform?
        var surface: SocialSurface?
        var creator: String
        var caption: String
        var observedAt: Date

        var identityKey: String {
            let cleanCreator = creator.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .joined()
            let cleanCaption = caption.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .prefix(8)
                .joined(separator: " ")
            let prefix = platform?.rawValue ?? "app"
            return "\(prefix)|\(cleanCreator)|\(cleanCaption)"
        }

        var shortLabel: String {
            let who = creator.trimmingCharacters(in: .whitespacesAndNewlines)
            let what = caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !who.isEmpty && !what.isEmpty {
                return "\(who) — \"\(String(what.prefix(70)))\""
            }
            return !who.isEmpty ? who : String(what.prefix(70))
        }
    }

    struct CompletedRun: Codable, Equatable, Sendable {
        let prompt: String
        let outcome: String
        let platform: SocialMediaPlatform?
        let actions: [SocialActionKind]
        let itemLabel: String?
        let completedAt: Date
    }

    static let maxRecentRuns = 8
    static let maxEngagedItems = 24

    var sourceID: String?
    var activePlatform: SocialMediaPlatform?
    var foregroundApp: String?
    var activeSurface: SocialSurface?
    var currentItem: ContentItem?
    var lastSearchQuery: String?
    var engagedItems: [String: [SocialActionKind]] = [:]
    var engagedOrder: [String] = []
    var recentRuns: [CompletedRun] = []
    var personaCategory: String?
    var updatedAt: Date = Date()

    var isEmpty: Bool {
        activePlatform == nil && foregroundApp == nil && activeSurface == nil
            && currentItem == nil && lastSearchQuery == nil && recentRuns.isEmpty
    }

    /// Screen source changes indicate a different capture feed or device; drop old visual context.
    mutating func reconcileSource(_ sourceID: String) {
        guard !sourceID.isEmpty else { return }
        if let existing = self.sourceID, existing != sourceID {
            clear()
        }
        self.sourceID = sourceID
    }

    mutating func clear() {
        activePlatform = nil
        foregroundApp = nil
        activeSurface = nil
        currentItem = nil
        lastSearchQuery = nil
        engagedItems = [:]
        engagedOrder = []
        recentRuns = []
        personaCategory = nil
        updatedAt = Date()
    }

    /// Update live context from one verified observation / planner turn.
    mutating func observe(decision: PhoneInteractionDecision,
                          snapshot: PhoneAppSnapshot,
                          dispatchedActions: [PhonePromptAction] = []) {
        reconcileSource(snapshot.frame.sourceID)
        updatedAt = snapshot.frame.capturedAt
        if let category = snapshot.persona?.category {
            personaCategory = category
        }

        if let surface = decision.socialSurface {
            activeSurface = surface
            if let platform = surface.platform {
                activePlatform = platform
                foregroundApp = platform.appName
            }
        } else if let player = decision.player, let surface = SocialSurface(rawValue: player.rawValue) {
            activeSurface = surface
            if let platform = surface.platform {
                activePlatform = platform
                foregroundApp = platform.appName
            }
        } else if decision.observation.state == .home || decision.observation.state == .spotlight {
            activeSurface = nil
            foregroundApp = nil
            currentItem = nil
        } else if let ocr = SocialSurface.identify(labels: snapshot.text) {
            activeSurface = ocr.surface
            if let platform = ocr.platform {
                activePlatform = platform
                foregroundApp = platform.appName
            }
        }

        if let app = decision.foregroundAppName, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            foregroundApp = app
            if let platform = SocialMediaPlatform(appName: app) {
                activePlatform = platform
            }
        }

        if case .view(_, let creator, let caption) = decision.decision {
            let trimmedCreator = creator.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCreator.isEmpty || !trimmedCaption.isEmpty {
                currentItem = ContentItem(
                    platform: activePlatform,
                    surface: activeSurface,
                    creator: trimmedCreator,
                    caption: trimmedCaption,
                    observedAt: snapshot.frame.capturedAt
                )
            }
        } else if let video = decision.observation.video, video.isValid, !video.identity.isEmpty {
            currentItem = ContentItem(
                platform: activePlatform,
                surface: activeSurface,
                creator: video.creator,
                caption: video.caption,
                observedAt: snapshot.frame.capturedAt
            )
        }

        if decision.contentSurface == .appSearch {
            for action in dispatchedActions {
                if case .typeText(let text) = action {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lastSearchQuery = trimmed }
                }
            }
        }

        if let socialAction = decision.socialAction {
            recordEngagement(socialAction)
        }
    }

    /// Record a verified engagement action on the current item (handling undo toggles cleanly).
    mutating func recordEngagement(_ action: SocialActionKind) {
        guard action.tracksPerItemEngagement, let key = currentItem?.identityKey else { return }
        var list = engagedItems[key] ?? []
        switch action {
        case .unlike:
            list.removeAll { $0 == .like }
        case .unfollow:
            list.removeAll { $0 == .follow }
        case .unsave:
            list.removeAll { $0 == .save }
        default:
            if !list.contains(action) { list.append(action) }
        }
        engagedItems[key] = list
        engagedOrder.removeAll { $0 == key }
        engagedOrder.append(key)
        while engagedOrder.count > Self.maxEngagedItems {
            let oldest = engagedOrder.removeFirst()
            engagedItems.removeValue(forKey: oldest)
        }
    }

    /// Record a completed command or sequential step into bounded recent history.
    mutating func recordCompleted(prompt: String,
                                  outcome: String,
                                  actions: [SocialActionKind] = [],
                                  personaCategory: String? = nil,
                                  at date: Date = Date()) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutcome = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return }
        if let personaCategory { self.personaCategory = personaCategory }
        for action in actions where action.tracksPerItemEngagement {
            recordEngagement(action)
        }
        let detected = SocialMediaPlatform.detect(in: trimmedPrompt).last
        let entry = CompletedRun(
            prompt: String(trimmedPrompt.prefix(240)),
            outcome: String(trimmedOutcome.prefix(240)),
            platform: activePlatform ?? detected,
            actions: actions,
            itemLabel: currentItem?.shortLabel,
            completedAt: date
        )
        recentRuns.append(entry)
        if recentRuns.count > Self.maxRecentRuns {
            recentRuns = Array(recentRuns.suffix(Self.maxRecentRuns))
        }
        updatedAt = date
    }

    func performedActionsOnCurrentItem() -> Set<SocialActionKind> {
        guard let key = currentItem?.identityKey, let actions = engagedItems[key] else { return [] }
        return Set(actions)
    }

    /// Compact context block supplied to the planner on cold turns, follow-up commands,
    /// thread rotations, or after subprocess recovery.
    var promptSummary: String? {
        guard !isEmpty else { return nil }
        var lines = ["Prior session context on this phone (verify against the CURRENT screenshot — live pixels always win):"]
        if let app = foregroundApp ?? activePlatform?.displayName {
            let surfaceText = activeSurface.map { " (\($0.rawValue))" } ?? ""
            lines.append("- Last active app: \(app)\(surfaceText)")
        } else if let surface = activeSurface {
            lines.append("- Last surface: \(surface.rawValue)")
        }
        if let item = currentItem {
            lines.append("- Last observed content: \(item.shortLabel)")
        }
        if let query = lastSearchQuery {
            lines.append("- Last in-app search query: \(query)")
        }
        let performed = performedActionsOnCurrentItem()
        if !performed.isEmpty {
            let labels = performed.map(\.rawValue).sorted().joined(separator: ", ")
            lines.append("- Already performed on current item: \(labels) (do not toggle off or repeat).")
        }
        if !recentRuns.isEmpty {
            lines.append("- Recent completed commands/steps:")
            for (index, run) in recentRuns.suffix(5).enumerated() {
                let itemNote = run.itemLabel.map { " [\($0)]" } ?? ""
                lines.append("  \(index + 1). \"\(run.prompt)\" -> \(run.outcome)\(itemNote)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Short 1-line UI label showing active phone context (e.g. "Instagram · @artsylolaco").
    var statusBadge: String? {
        var parts: [String] = []
        if let app = activePlatform?.displayName ?? foregroundApp {
            parts.append(app)
        }
        if let creator = currentItem?.creator, !creator.isEmpty {
            parts.append(creator)
        } else if let surface = activeSurface {
            parts.append(surface.displayName)
        } else if !recentRuns.isEmpty {
            parts.append("\(recentRuns.count) prior \(recentRuns.count == 1 ? "task" : "tasks")")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
