import Foundation

public protocol SemanticIfEvaluating: Sendable {
    func evaluate(_ row: SemanticIfRow) async throws -> SemanticIfResult
}

public struct SemanticIfRow: Sendable, Equatable {
    public var id: String
    public var state: SemanticIfJSON
    public var question: String
    public var options: [SemanticIfDecision.Option]

    public init(id: String, state: SemanticIfJSON, question: String, options: [SemanticIfDecision.Option]) {
        self.id = id
        self.state = state
        self.question = question
        self.options = options
    }

    public init(_ decision: SemanticIfDecision) {
        self.init(id: decision.id, state: decision.state, question: decision.question, options: decision.options)
    }

    public var decision: SemanticIfDecision {
        SemanticIfDecision(id: id, state: state, question: question, options: options)
    }
}

public struct SemanticIfResult: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case option(String)
        case uncertain
    }
    public var decision: Decision
    public var evidence: String
    public var promptHash: String
    public var selected: String? {
        if case .option(let id) = decision { id } else { nil }
    }

    public init(selected: String?, evidence: String = "", promptHash: String = "") {
        self.decision = selected.map(Decision.option) ?? .uncertain
        self.evidence = evidence
        self.promptHash = promptHash
    }
}

public enum AccountScreenPrompt {
    public static let question = "What kind of screen is this?"
    public static let options: [SemanticIfDecision.Option] = [
        .init(id: "profile", description: "A social media profile page showing account information, a username, followers, or videos."),
        .init(id: "signed-out", description: "A login or sign-up screen asking the user to sign in or choose an account."),
        .init(id: "unknown", description: "A different screen or unreadable text."),
    ]

    public static func row(platform: String, ocrText: [String], visualEvidence: String? = nil) -> SemanticIfRow {
        let visual = visualEvidence?.trimmingCharacters(in: .whitespacesAndNewlines)
        let evidence = visual.flatMap { $0.isEmpty ? nil : $0 }
            ?? (ocrText.isEmpty ? "[No readable screen text]" : ocrText.joined(separator: "\n"))
        return SemanticIfRow(id: "warmup.account.\(platform.lowercased())",
            state: .string(evidence),
            question: question, options: options)
    }

    public static func hasSignInControls(_ ocrText: [String]) -> Bool {
        ocrText.contains { text in
            let label = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return label.range(of: #"^(log in|sign in|sign up)( to .+)?$|^continue with .+$"#, options: .regularExpression) != nil
        }
    }

    public static func handles(in text: String) -> [String] {
        let expression = try! NSRegularExpression(pattern: #"(?<![a-zA-Z0-9_])@([a-zA-Z0-9_.-]{1,40})(?![a-zA-Z0-9_.-])"#)
        let string = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: string.length))
            .compactMap { match in
                let token = string.substring(with: match.range(at: 1))
                let suffix = string.substring(from: NSMaxRange(match.range))
                guard !isTruncated(token), suffix.range(of: #"^\s*(…|\.\s*\.\s*\.)"#, options: .regularExpression) == nil else { return nil }
                return token.lowercased()
            }
    }

    /// Handles in the profile header band, never feed captions or creator rows; Instagram shows a bare top-bar username.
    public static func headerHandles(_ lines: [(text: String, minY: Double)], platform: String) -> [String] {
        let header = lines.filter { $0.minY < 0.45 }
        let handles = header.flatMap { handles(in: $0.text) }
        guard handles.isEmpty, platform.lowercased() == "instagram" else { return handles }
        return header.filter { $0.minY < 0.12 }.compactMap { username(in: $0.text) }
    }

    public static func isTruncated(_ text: String) -> Bool {
        text.contains("…") || text.range(of: #"\.\s*\.\s*\."#, options: .regularExpression) != nil
    }

    public static func username(in text: String) -> String? {
        // Keep clipping evidence: stripping punctuation first turns "username..." into a false exact identity.
        guard !isTruncated(text) else { return nil }
        let name = text.replacingOccurrences(of: #"\s+[vV⌄˅▾▼⌵~]$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^[^a-zA-Z0-9_]+|[^a-zA-Z0-9_]+$"#, with: "", options: .regularExpression)
            .lowercased()
        guard name.range(of: #"^[a-z0-9._]{1,30}$"#, options: .regularExpression) != nil,
              name.contains(where: \.isLetter) else { return nil }
        return name
    }

    /// A non-matching handle is a terminal mismatch only on the signed-in account's own profile page.
    public static func outcome(surface: SemanticIfResult.Decision, expectedHandle: String,
                               observedHandles: [String], signInControlsVisible: Bool? = nil,
                               ownProfileVisible: Bool? = nil) -> String? {
        if signInControlsVisible == true { return "signed-out" }
        switch surface {
        case .option("signed-out"): return signInControlsVisible == false ? "unreadable" : "signed-out"
        case .option("profile"):
            func normalize(_ handle: String) -> String {
                String(handle.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" })).lowercased()
            }
            let handles = Set(observedHandles.map(normalize).filter { !$0.isEmpty })
            guard handles.count == 1, let observed = handles.first else { return "unreadable" }
            if observed == normalize(expectedHandle) { return "matches" }
            return ownProfileVisible == true ? "mismatch" : "unreadable"
        case .option("unknown"), .uncertain: return "unreadable"
        case .option: return nil
        }
    }
}
