import Foundation

enum WarmUpAccountClassifier {
    struct FailureMode: Equatable, Sendable {
        let id: String
        let detection: String
    }

    enum ClassifierError: Error, Equatable {
        case missingFailureMode(String)
        case unknownOption(String)
    }

    static let optionIDs = ["matches", "mismatch", "signed-out", "unreadable"]

    static let successCriteria = "A complete OCR username from the own profile or selected account row matches the task account handle exactly (case-insensitive); no sign-in surface; any username dropdown has been closed without switching accounts"

    static let failureModes: [FailureMode] = [
        FailureMode(id: "signed-out",
            detection: "screen.state == foregroundApp and OCR finds 'Log in' / 'Sign up' / 'Continue with'"),
        FailureMode(id: "handle-mismatch",
            detection: "own-profile or selected-account markers visible and a complete, untruncated OCR handle (confidence >= 0.85, case-insensitive, '@' stripped) != the task account handle"),
        FailureMode(id: "handle-unreadable",
            detection: "profile or account dropdown visible but no complete current-account username can be verified after 3 fresh frames"),
    ]

    static func options(successCriteria: String = Self.successCriteria,
                        failureModes: [FailureMode] = Self.failureModes) throws -> [SemanticIfDecision.Option] {
        func detection(_ id: String) throws -> String {
            guard let mode = failureModes.first(where: { $0.id == id }) else {
                throw ClassifierError.missingFailureMode(id)
            }
            return mode.detection
        }
        return [
            .init(id: "matches", description: successCriteria),
            .init(id: "mismatch", description: try detection("handle-mismatch")),
            .init(id: "signed-out", description: try detection("signed-out")),
            .init(id: "unreadable", description: try detection("handle-unreadable")),
        ]
    }

    static func row(platform: String, accountLocation: String, handle: String, ocrText: [String],
                    successCriteria: String = Self.successCriteria,
                    failureModes: [FailureMode] = Self.failureModes, visualEvidence: String? = nil) throws -> SemanticIfRow {
        _ = try options(successCriteria: successCriteria, failureModes: failureModes)
        return AccountScreenPrompt.row(platform: platform, ocrText: ocrText, visualEvidence: visualEvidence)
    }

    static func classify(frame: PhoneScreenFrame, platform: String, accountLocation: String,
                         handle: String, scorer: any SemanticIfEvaluating,
                         observation: PhoneScreenObservation? = nil, accountPicker: Bool = false) async throws -> WarmUpAccountDecision {
        let regions = (try? await PhoneSubmissionGuard.recognizeText(in: frame)) ?? []
        return try await classify(regions: regions, platform: platform, accountLocation: accountLocation,
            handle: handle, scorer: scorer, observation: observation, accountPicker: accountPicker)
    }

    static func classify(regions: [PhoneSubmissionGuard.TextRegion], platform: String, accountLocation: String,
                         handle: String, scorer: any SemanticIfEvaluating,
                         observation: PhoneScreenObservation? = nil, accountPicker: Bool = false) async throws -> WarmUpAccountDecision {
        let handle = String(handle.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" }))
        let ordered = regions.sorted { ($0.bounds.minY, $0.bounds.minX) < ($1.bounds.minY, $1.bounds.minX) }
        if accountPicker {
            return try await classifyInstagramPicker(regions: ordered, platform: platform, handle: handle, scorer: scorer)
        }
        let row = try row(platform: platform, accountLocation: accountLocation,
            handle: handle, ocrText: ordered.map(\.text), visualEvidence: observation?.checkEvidence ?? observation?.evidence)
        let ownProfile = PhoneScreenSignal.ownProfile.matches(ordered.map {
            .init(text: $0.text, confidence: $0.confidence, bounds: $0.bounds)
        }, network: WarmUpScript.Network(rawValue: platform))
        let signIn = AccountScreenPrompt.hasSignInControls(ordered.filter { $0.confidence >= 0.6 }.map(\.text))
        // Own-profile OCR already proves the surface, so the LLM is asked only when those markers are missing.
        let result: SemanticIfResult? = if ownProfile && !signIn { nil } else { try await scorer.evaluate(row) }
        guard var selected = AccountScreenPrompt.outcome(surface: result?.decision ?? .option("profile"),
            expectedHandle: handle, observedHandles: readableHandles(in: ordered, platform: platform),
            signInControlsVisible: signIn, ownProfileVisible: ownProfile) else {
            throw ClassifierError.unknownOption(result?.selected ?? "unknown")
        }
        if selected == "mismatch", readableHandles(in: ordered.filter { $0.confidence >= 0.85 }, platform: platform).isEmpty {
            selected = "unreadable"
        }
        guard let outcome = WarmUpAccountDecision.Outcome(rawValue: selected) else {
            throw ClassifierError.unknownOption(result?.selected ?? "unknown")
        }
        let evidence: String
        switch outcome {
        case .matches:
            evidence = "Account check: the \(platform) profile shows @\(handle)."
        case .mismatch:
            let observed = observedHandle(in: ordered, platform: platform).map { "@\($0)" } ?? "a different handle"
            evidence = "The \(platform) profile shows \(observed), not the persona's @\(handle). Sign the phone into @\(handle) or update the persona, then run again. No input was sent."
        case .signedOut:
            evidence = "\(platform) is signed out or showing a sign-in screen. Sign in as @\(handle) on the phone itself; ShortReel never enters credentials. No input was sent."
        case .unreadable:
            evidence = "The \(platform) profile handle could not be read from the current screen."
        }
        return WarmUpAccountDecision(outcome: outcome, evidence: evidence,
            promptHash: result?.promptHash ?? "")
    }

    static func readableHandles(in regions: [PhoneSubmissionGuard.TextRegion], platform: String = "") -> [String] {
        AccountScreenPrompt.headerHandles(regions.filter { $0.confidence >= 0.6 }.map { ($0.text, Double($0.bounds.minY)) },
            platform: platform)
    }

    static func observedHandle(in regions: [PhoneSubmissionGuard.TextRegion], platform: String = "") -> String? {
        readableHandles(in: regions, platform: platform).first
    }

    /// The model identifies the selected row; exact, complete OCR text supplies the identity. Merely listing the expected account is insufficient.
    static func classifyInstagramPicker(regions: [PhoneSubmissionGuard.TextRegion], platform: String,
                                        handle: String, scorer: any SemanticIfEvaluating) async throws -> WarmUpAccountDecision {
        let unreadable = WarmUpAccountDecision(outcome: .unreadable,
            evidence: "The full username of the selected Instagram account could not be verified in the dropdown.")
        guard platform == "Instagram", !AccountScreenPrompt.hasSignInControls(regions.map(\.text)) else { return unreadable }
        var names: [String] = []
        for region in regions where region.confidence >= 0.85 {
            if let name = AccountScreenPrompt.username(in: region.text), !names.contains(name) { names.append(name) }
        }
        guard !names.isEmpty, names.count <= 15 else { return unreadable }
        let options = names.enumerated().map { index, name in
            SemanticIfDecision.Option(id: "row\(index)", description: "The dropdown marks the full username @\(name) as the currently selected account.")
        }
        let row = SemanticIfRow(id: "warmup.account.instagram-picker", state: .string(regions.map(\.text).joined(separator: "\n")),
            question: "In Instagram's open username dropdown, which full username row has the current-account checkmark or selected indicator? Ignore the background profile, other listed accounts, and Add account. If clipped or ambiguous, choose unknown. Do not switch accounts.",
            options: options + [.init(id: "unknown", description: "The dropdown or a unique selected account with a fully readable username is not visible.")])
        let result = try await scorer.evaluate(row)
        guard let selected = result.selected, selected != "unknown" else { return unreadable }
        guard let index = options.firstIndex(where: { $0.id == selected }) else { throw ClassifierError.unknownOption(selected) }
        let observed = names[index]
        let matches = observed == handle.lowercased()
        return .init(outcome: matches ? .matches : .mismatch,
            evidence: matches ? "Account check: Instagram's selected account is @\(observed)."
                : "Instagram's selected account is @\(observed), not the persona's @\(handle). No account was switched.",
            promptHash: result.promptHash)
    }
}
