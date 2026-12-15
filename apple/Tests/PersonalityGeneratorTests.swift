import Foundation

@main
struct PersonalityGeneratorTests {
    enum Failure: Error { case assertion(String), unavailable }

    static func response(_ changes: [String: Any] = [:]) throws -> Data {
        var result: [String: Any] = [
            "category": "  City commuter  ", "demographics": ["aged 25–34", "in Chicago"],
            "background": "  Works night shifts.  ", "interests": "Bikes to work.",
            "goals": "Prefers   practical advice.", "voice": "",
            "question": "Does the budget cover maintenance?"
        ]
        result.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: result)
    }

    static func main() async throws {
        let notes = "Nurse aged 25–34 in Chicago. Bikes to work after night shifts. Wants practical advice."
        let result = try await PersonalityGenerator.reframe(category: "", notes: " \(notes) \n") { prompt, instructions, schema in
            let input = try JSONDecoder().decode([String: String].self, from: Data(prompt.utf8))
            guard input == ["category": "", "notes": notes],
                  instructions.contains("Never infer demographics"),
                  let contract = try JSONSerialization.jsonObject(with: schema) as? [String: Any],
                  contract["additionalProperties"] as? Bool == false,
                  contract["required"] as? [String] == ["background", "category", "demographics", "goals", "interests", "question", "voice"] else {
                throw Failure.assertion("Wrong source, platform leak or missing profile contract")
            }
            return try response()
        }
        guard result.category == "City commuter", result.profile.contains("Demographics\naged 25–34 · in Chicago"),
              !result.profile.contains("Voice"), !result.profile.contains("budget"), result.question.contains("budget"),
              result.profile.contains("Prefers practical advice.") else { throw Failure.assertion("Profile formatting or clarification failed") }

        let supplied = try await PersonalityGenerator.reframe(category: "  Bicycle mechanic ",
            notes: String(repeating: "👩🏽‍💻", count: PersonalityGenerator.maximumBriefLength)) { _, _, _ in
            try response(["demographics": []])
        }
        guard supplied.category == "Bicycle mechanic", !supplied.profile.contains("Demographics") else {
            throw Failure.assertion("Supplied category replaced or missing demographic invented")
        }
        for invalid in ["", " \n ", String(repeating: "a", count: PersonalityGenerator.maximumBriefLength + 1)] {
            do {
                _ = try await PersonalityGenerator.reframe(category: "Reader", notes: invalid) { _, _, _ in
                    throw Failure.assertion("Invalid notes reached provider")
                }
                throw Failure.assertion("Invalid input accepted")
            } catch PersonalityGenerator.GenerationError.invalidBrief {}
        }
        for invalid in [Data("broken".utf8), Data("{}".utf8), Data(repeating: 32, count: 16_385),
                        try response(["network": "X"]), try response(["voice": 2]),
                        try response(["interests": String(repeating: "a", count: 2_001)]),
                        try response(["background": "", "interests": " ", "goals": "", "demographics": []])] {
            do {
                _ = try await PersonalityGenerator.reframe(category: "", notes: notes) { _, _, _ in invalid }
                throw Failure.assertion("Malformed profile accepted")
            } catch PersonalityGenerator.GenerationError.invalidResponse {}
        }
        do {
            _ = try await PersonalityGenerator.reframe(category: "", notes: notes) { _, _, _ in
                try response(["demographics": ["aged 25–34", "in Seattle"]])
            }
            throw Failure.assertion("Unsupported demographic accepted")
        } catch PersonalityGenerator.GenerationError.unsupportedDemographic {}
        for fragment in ["male", "20", "York"] {
            do {
                _ = try await PersonalityGenerator.reframe(category: "Reader", notes: "Female, aged 20–29, living in Yorkshire.") { _, _, _ in
                    try response(["demographics": [fragment]])
                }
                throw Failure.assertion("Accepted a fragment that changes the source demographic")
            } catch PersonalityGenerator.GenerationError.unsupportedDemographic {}
        }
        do {
            _ = try await PersonalityGenerator.reframe(category: "", notes: notes) { _, _, _ in throw Failure.unavailable }
            throw Failure.assertion("Provider error swallowed")
        } catch Failure.unavailable {}
        let task = Task {
            try await PersonalityGenerator.reframe(category: "", notes: notes) { _, _, _ in
                try? await Task.sleep(for: .milliseconds(50))
                return try response()
            }
        }
        task.cancel()
        do { _ = try await task.value; throw Failure.assertion("Cancelled request produced a profile") }
        catch is CancellationError {}
        print("Persona reframe tests passed (schema, source checks, unknowns, ambiguity, Unicode, errors, cancellation)")
    }
}
