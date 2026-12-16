import Foundation

/// Decomposes sequential multi-step user instructions ("do A, then do B, then do C")
/// into ordered steps while preserving full context across steps.
struct PhoneTaskSequence: Equatable, Sendable {
    struct Step: Identifiable, Equatable, Sendable {
        let id: Int
        let instruction: String
        var outcome: String?
        var actions: [SocialActionKind]

        var isCompleted: Bool { outcome != nil }
    }

    let originalGoal: String
    private(set) var steps: [Step]
    private(set) var currentIndex: Int = 0
    var didSearchInSequence = false
    var lastResolvedPlatform: SocialMediaPlatform?

    var currentStep: Step { steps[min(currentIndex, steps.count - 1)] }
    var hasNextStep: Bool { currentIndex + 1 < steps.count }
    var isComplete: Bool { currentIndex >= steps.count }
    var completedSteps: [Step] { steps.filter(\.isCompleted) }
    var remainingSteps: [Step] {
        guard currentIndex + 1 < steps.count else { return [] }
        return Array(steps[(currentIndex + 1)...])
    }

    /// Returns `nil` for single-step objectives so simple tasks stay completely untouched.
    init?(goal: String, initialPlatform: SocialMediaPlatform? = nil) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= DevicePromptPlanner.maximumPromptLength else { return nil }
        // Don't split questions or conditionals like "if X then Y".
        guard !Self.isQuestionOrConditionalOnly(trimmed) else { return nil }

        let clauses = Self.decompose(trimmed)
        guard clauses.count >= 2 else { return nil }

        self.originalGoal = trimmed
        self.lastResolvedPlatform = initialPlatform
        self.steps = clauses.enumerated().map { index, clause in
            Step(id: index + 1, instruction: clause, outcome: nil, actions: SocialActionLibrary.detectActions(in: clause))
        }
    }

    mutating func advance(outcome: String, platform: SocialMediaPlatform? = nil, searched: Bool = false) {
        guard currentIndex < steps.count else { return }
        steps[currentIndex].outcome = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        if let platform { lastResolvedPlatform = platform }
        if searched { didSearchInSequence = true }
        currentIndex += 1
    }

    /// Compact step-tracker context injected into the planner prompt on every turn.
    var promptContext: String {
        guard currentIndex < steps.count else { return "" }
        let total = steps.count
        let number = currentIndex + 1
        var lines = ["Sequential plan (Step \(number) of \(total)):"]
        if !completedSteps.isEmpty {
            lines.append("Completed steps:")
            for step in completedSteps {
                lines.append("  \(step.id). \(step.instruction) -> \(step.outcome ?? "Done")")
            }
        }
        lines.append("CURRENT STEP [\(number)/\(total)]: \(currentStep.instruction)")
        if !remainingSteps.isEmpty {
            lines.append("Upcoming steps (do NOT execute yet; finish current step first):")
            for step in remainingSteps {
                lines.append("  \(step.id). \(step.instruction)")
            }
            lines.append("Execute ONLY step \(number) of \(total) right now. Once step \(number) is visibly verified, return kind=\"done\" with a concise summary of step \(number) so ShortReel advances to step \(number + 1).")
        } else {
            lines.append("This is the FINAL step (\(number) of \(total)). Once verified, return kind=\"done\" with a concise summary.")
        }
        return lines.joined(separator: "\n")
    }

    var progressLabel: String {
        let number = min(currentIndex + 1, steps.count)
        let preview = String(currentStep.instruction.prefix(64))
        return "Step \(number) of \(steps.count): \(preview)…"
    }

    var combinedSummary: String {
        let parts = completedSteps.map { step -> String in
            let text = (step.outcome?.isEmpty == false ? step.outcome! : step.instruction)
            return "\(step.id). \(text)"
        }
        guard parts.count > 1 else { return parts.first ?? "Completed." }
        return "Completed \(parts.count) steps: " + parts.joined(separator: " ")
    }

    // MARK: - Decomposition

    private static func isQuestionOrConditionalOnly(_ text: String) -> Bool {
        let lower = text.lowercased().replacingOccurrences(of: "’", with: "'")
        if lower.range(of: #"^\s*(?:why|what|how|describe|explain|is there|can you tell me)\b"#, options: .regularExpression) != nil {
            return true
        }
        // Guard "if ... then ..." conditionals from being mistaken for sequential "then".
        if lower.range(of: #"\bif\b[^.;\n]*\bthen\b"#, options: .regularExpression) != nil,
           lower.range(of: #"[;\n]|\band then\b|\bafter that\b"#, options: .regularExpression) == nil {
            return true
        }
        return false
    }

    /// Splits a goal into sequential clauses. Uses explicit sequential markers first
    /// (`then`, `and then`, `after that`, `afterwards`, `;`, newlines, numbered lists),
    /// then carefully splits multi-action social media comma/`and` chains without
    /// breaking single-step goals or existing navigation prefixes.
    static func decompose(_ goal: String) -> [String] {
        // Phase 1: Split on explicit sequential boundaries outside quotes.
        let explicit = splitExplicitSequence(goal)
        if explicit.count >= 2 {
            // Also refine any clause inside an explicit sequence that itself contains multiple distinct social actions
            // (e.g., "Open Instagram, then like this reel and follow the creator").
            let refined = explicit.flatMap { splitSocialActionChain($0, allowTwoActionSplit: true) }
            return mergeShortFragments(refined)
        }

        // Phase 2: Without explicit `then`/`;`/newlines, only split when the objective
        // clearly chains multiple distinct social media actions (excluding plain "Open App and <single step>").
        let socialChain = splitSocialActionChain(goal, allowTwoActionSplit: false)
        if socialChain.count >= 2 {
            return mergeShortFragments(socialChain)
        }
        return [goal]
    }

    private static func splitExplicitSequence(_ input: String) -> [String] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Handle numbered lists like "1. Open Instagram 2. Search for art 3. Like it"
        if let numbered = splitNumberedList(trimmed), numbered.count >= 2 {
            return numbered
        }

        let chars = Array(trimmed)
        var clauses: [String] = []
        var buffer = ""
        var quote: Character?
        var escaped = false
        var index = 0

        func flush() {
            let cleaned = cleanClause(buffer)
            if !cleaned.isEmpty { clauses.append(cleaned) }
            buffer = ""
        }

        func matchWordSequence(_ words: String, at pos: Int) -> Int? {
            let target = Array(words)
            guard pos + target.count <= chars.count else { return nil }
            let boundaryBefore = pos == 0 || chars[pos - 1].isWhitespace || chars[pos - 1] == "," || chars[pos - 1] == "."
            guard boundaryBefore else { return nil }
            for offset in 0..<target.count {
                if chars[pos + offset].lowercased() != String(target[offset]) { return nil }
            }
            let after = pos + target.count
            let boundaryAfter = after == chars.count || chars[after].isWhitespace || chars[after] == "," || chars[after] == ":"
            guard boundaryAfter else { return nil }
            return after
        }

        while index < chars.count {
            let ch = chars[index]
            if let q = quote {
                buffer.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == q && !( (q == "'" || q == "’") && index + 1 < chars.count && (chars[index + 1].isLetter || chars[index + 1].isNumber) ) {
                    quote = nil
                }
                index += 1
                continue
            }
            if let q = closingQuote(for: ch), ch != "'" || index == 0 || chars[index - 1].isWhitespace {
                quote = q
                buffer.append(ch)
                index += 1
                continue
            }
            if ch == ";" || ch.isNewline {
                flush()
                index += 1
                continue
            }

            // Explicit sequential connectors (ordered longest-first).
            let connectors = ["and then", "after that", "followed by", "afterwards", "then", "finally", "next"]
            var matchedConnector: (String, Int)?
            for connector in connectors {
                if let end = matchWordSequence(connector, at: index) {
                    // "next" is only a step separator when preceded by punctuation (comma/period)
                    // or followed by comma + verb (not "next video" / "next reel").
                    if connector == "next" {
                        let precededByPunct = buffer.trimmingCharacters(in: .whitespaces).hasSuffix(",")
                            || buffer.trimmingCharacters(in: .whitespaces).hasSuffix(".")
                        let followedByComma = end < chars.count && chars[end] == ","
                        guard precededByPunct && followedByComma else { continue }
                    }
                    // "then" inside "if ... then" stays together.
                    if connector == "then",
                       buffer.lowercased().range(of: #"\bif\b"#, options: .regularExpression) != nil {
                        continue
                    }
                    // "finally" only splits when non-empty buffer precedes it.
                    if connector == "finally", cleanClause(buffer).isEmpty {
                        continue
                    }
                    matchedConnector = (connector, end)
                    break
                }
            }
            if let (_, end) = matchedConnector {
                flush()
                index = end
                while index < chars.count && (chars[index] == "," || chars[index] == ":" || chars[index].isWhitespace) {
                    index += 1
                }
                continue
            }

            buffer.append(ch)
            index += 1
        }
        flush()
        return clauses
    }

    private static func splitNumberedList(_ input: String) -> [String]? {
        let pattern = #"(?:^|\s)(\d{1,2})[.)]\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(input.startIndex..., in: input)
        let matches = regex.matches(in: input, range: range)
        guard matches.count >= 2 else { return nil }
        let numbers = matches.compactMap { match -> Int? in
            guard let r = Range(match.range(at: 1), in: input) else { return nil }
            return Int(input[r])
        }
        guard numbers.first == 1, numbers == Array(1...numbers.count) else { return nil }
        var clauses: [String] = []
        for idx in 0..<matches.count {
            let start = Range(matches[idx].range, in: input)!.upperBound
            let end = idx + 1 < matches.count ? Range(matches[idx + 1].range, in: input)!.lowerBound : input.endIndex
            let clause = cleanClause(String(input[start..<end]))
            if !clause.isEmpty { clauses.append(clause) }
        }
        return clauses
    }

    /// Splits a clause like "Open Instagram, search for drawing, watch 2 videos for 10s, like the second one, and follow the creator"
    /// or "Like this video and follow the creator" into individual sequential steps.
    private static func splitSocialActionChain(_ clause: String, allowTwoActionSplit: Bool) -> [String] {
        let actions = SocialActionLibrary.detectActions(in: clause)
        let nonLaunchActions = actions.filter { $0 != .openApp }
        // Require at least 2 distinct social actions (and outside explicit `then`, at least 2 non-openApp actions)
        // so single-step navigation prefixes ("Open TikTok and read the title", "Scroll down and tap General",
        // "Find the document in Files, open it, and read the title") stay intact.
        let requiredNonLaunch = allowTwoActionSplit ? 2 : 2
        guard nonLaunchActions.count >= requiredNonLaunch else { return [clause] }

        // Split on commas and ", and " / " and " outside quotes when the right-hand side begins with a clear action verb.
        let rawParts = splitCommaAndClauses(clause)
        guard rawParts.count >= 2 else { return [clause] }

        // Verify each resulting part is actually an actionable step (contains a verb or social action).
        let valid = rawParts.allSatisfy { part in
            !SocialActionLibrary.detectActions(in: part).isEmpty || startsWithActionVerb(part)
        }
        return valid ? rawParts : [clause]
    }

    private static func splitCommaAndClauses(_ input: String) -> [String] {
        let chars = Array(input)
        var parts: [String] = []
        var buffer = ""
        var quote: Character?
        var escaped = false
        var index = 0

        func flush() {
            let cleaned = cleanClause(buffer)
            if !cleaned.isEmpty { parts.append(cleaned) }
            buffer = ""
        }

        func remainingText(from pos: Int) -> String {
            var p = pos
            while p < chars.count && (chars[p].isWhitespace || chars[p] == ",") { p += 1 }
            // Strip optional leading "and " after a comma.
            let tail = String(chars[p...])
            if tail.lowercased().hasPrefix("and ") {
                return String(tail.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            return tail
        }

        while index < chars.count {
            let ch = chars[index]
            if let q = quote {
                buffer.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == q && !( (q == "'" || q == "’") && index + 1 < chars.count && (chars[index + 1].isLetter || chars[index + 1].isNumber) ) {
                    quote = nil
                }
                index += 1
                continue
            }
            if let q = closingQuote(for: ch), ch != "'" || index == 0 || chars[index - 1].isWhitespace {
                quote = q
                buffer.append(ch)
                index += 1
                continue
            }

            // Comma separator (optionally followed by "and ")
            if ch == "," {
                let tail = remainingText(from: index + 1)
                if !cleanClause(buffer).isEmpty, startsWithActionVerb(tail) {
                    flush()
                    index += 1
                    while index < chars.count && chars[index].isWhitespace { index += 1 }
                    if index + 4 <= chars.count,
                       String(chars[index..<(index + 4)]).lowercased() == "and " {
                        index += 4
                    }
                    continue
                }
            }

            // Bare " and " separator (e.g., "like this video and follow the creator")
            if index + 5 <= chars.count,
               String(chars[index..<(index + 5)]).lowercased() == " and " {
                let tail = String(chars[(index + 5)...]).trimmingCharacters(in: .whitespaces)
                let lhs = cleanClause(buffer)
                let isRangeOrGesture = lhs.lowercased().range(of: #"\bbetween\s+\d+(?:\.\d+)?$"#, options: .regularExpression) != nil
                    || tail.lowercased().hasPrefix("hold")
                if !lhs.isEmpty, !isRangeOrGesture,
                   startsWithActionVerb(tail),
                   !SocialActionLibrary.detectActions(in: lhs).isEmpty,
                   !SocialActionLibrary.detectActions(in: tail).isEmpty {
                    flush()
                    index += 5
                    continue
                }
            }

            buffer.append(ch)
            index += 1
        }
        flush()
        return parts
    }

    private static func startsWithActionVerb(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pattern = #"^(?:(?:please|just|now|also)\s+)*(?:open|launch|go|return|switch|search|look|find|filter|watch|view|read|spend|linger|play|pause|resume|unpause|mute|unmute|expand|like|unlike|heart|dislike|follow|unfollow|subscribe|unsubscribe|save|unsave|bookmark|unbookmark|repost|retweet|quote|share|copy|comment|reply|leave|write|post|add|type|send|dm|message|create|compose|tweet|swipe|scroll|skip|next|previous|refresh|reload|close|dismiss|hide|tap|click|select|pick|choose|check|visit|mark|not interested)\b"#
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    private static func cleanClause(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(",") || result.hasPrefix(".") || result.hasPrefix(";") {
            result.removeFirst()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while result.hasSuffix(",") || result.hasSuffix(";") {
            result.removeLast()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip leading conversational step fillers ("first, ", "second, ", "finally, ")
        result = result.replacingOccurrences(
            of: #"(?i)^(?:first|second|third|fourth|fifth|lastly|finally)(?:,\s*|\s+)"#,
            with: "", options: .regularExpression
        )
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mergeShortFragments(_ clauses: [String]) -> [String] {
        var merged: [String] = []
        for clause in clauses {
            let trimmed = cleanClause(clause)
            guard !trimmed.isEmpty else { continue }
            // Cap at 12 steps to avoid runaway decomposition.
            if merged.count >= 12 {
                merged[merged.count - 1] += ", then " + trimmed
            } else {
                merged.append(trimmed)
            }
        }
        return merged
    }

    private static func closingQuote(for opening: Character) -> Character? {
        switch opening {
        case "\"": "\""
        case "'": "'"
        case "“": "”"
        case "‘": "’"
        default: nil
        }
    }
}
