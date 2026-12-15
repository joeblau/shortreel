import Foundation

/// Synthetic callbacks only. No permission prompt, microphone access, or provider calls.
@main @MainActor
enum PhoneSpeechInputTests {
    typealias Speech = PhoneSpeechInput

    @MainActor private final class FakeMicrophone {
        var receivers: [Speech.Receiver] = []
        var stops = 0
        var cancellations = 0

        func start(_ receive: @escaping Speech.Receiver) async throws -> Speech.Recording {
            receivers.append(receive)
            return .init(finish: { self.stops += 1 }, cancel: { self.cancellations += 1 })
        }
    }

    private static func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Speech state did not settle")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    static func main() async throws {
        let mic = FakeMicrophone()
        let speech = Speech(start: mic.start)
        let identity = ObjectIdentifier(mic)
        let draft = Speech.Target(device: "first", session: identity, run: nil, persona: nil, draft: "Open")
        let run = Speech.Target(device: "first", session: identity, run: UUID(), persona: nil, draft: "")
        precondition(!speech.isActive && mic.receivers.isEmpty)
        speech.begin(draft)
        try await wait { speech.phase == .listening }
        let first = mic.receivers[0]
        first(.partial("Notes"))
        precondition(speech.preview == "Open Notes" && speech.take(for: draft) == nil)
        speech.finish()
        speech.finish()
        precondition(mic.stops == 1 && speech.phase == .finishing && !speech.ready)
        first(.final("  Safari  "))
        precondition(speech.take(for: draft) == "Open Safari")
        first(.final("Chrome"))
        precondition(!speech.isActive && speech.take(for: draft) == nil && mic.cancellations == 1)

        speech.begin(run)
        try await wait { speech.phase == .listening }
        let second = mic.receivers[1]
        second(.partial("Visit"))
        speech.cancel()
        second(.final("Visit the homepage"))
        precondition(!speech.ready && speech.preview.isEmpty && !speech.isActive)

        for changed in [
            Speech.Target(device: "second", session: identity, run: run.run, persona: nil, draft: ""),
            Speech.Target(device: "first", session: ObjectIdentifier(speech), run: run.run, persona: nil, draft: ""),
            Speech.Target(device: "first", session: identity, run: UUID(), persona: nil, draft: ""),
            Speech.Target(device: "first", session: identity, run: run.run, persona: nil, draft: "New draft"),
            Speech.Target(device: "first", session: identity, run: run.run,
                          persona: .init(category: "Visitor", description: "Reads"), draft: ""),
            draft
        ] {
            speech.begin(run)
            try await wait { speech.phase == .listening }
            mic.receivers.last?(.final("Read the title"))
            precondition(speech.ready && speech.take(for: changed) == nil)
            precondition(!speech.isActive && speech.message != nil)
        }

        speech.begin(run)
        try await wait { speech.phase == .listening }
        first(.final("Old target"))
        precondition(!speech.ready && speech.preview.isEmpty)
        mic.receivers.last?(.final("Read the title"))
        precondition(speech.take(for: run) == "Read the title")

        for termination in [Speech.Update.final("   "), .failed] {
            speech.begin(draft)
            try await wait { speech.phase == .listening }
            mic.receivers.last?(.partial("Something"))
            mic.receivers.last?(termination)
            precondition(!speech.isActive && !speech.ready && speech.message != nil)
        }

        speech.begin(run)
        try await wait { speech.phase == .listening }
        let oldWindow = mic.receivers.last
        let rejected = Speech { _ in throw CocoaError(.userCancelled) }
        rejected.begin(run)
        oldWindow?(.final("Old window"))
        precondition(!speech.isActive && !speech.ready && speech.message != nil)
        try await wait { !rejected.isActive }
        precondition(!rejected.ready && rejected.message != nil)
        print("Speech tests passed (partial, final, stop, cancellation, stale targets, failures)")
    }
}
