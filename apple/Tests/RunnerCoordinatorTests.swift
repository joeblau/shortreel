import Foundation

@main @MainActor
enum RunnerCoordinatorTests {
    enum Fixture: Error { case stopBeforeLaunching }

    static func main() async throws {
        var calls: [String] = []
        var first: CheckedContinuation<Void, Never>?
        let coordinator = RunnerCoordinator { udid in
            calls.append(udid)
            if udid == "slow" { await withCheckedContinuation { first = $0 } }
            // Never invoke a system process or connect to a physical device.
            throw Fixture.stopBeforeLaunching
        }
        await coordinator.reconcile(["a": "slow", "b": "fast"])
        try await until { first != nil && calls.contains("fast") }
        let retry = Task { await coordinator.retry("a") }
        try await until { coordinator.states["a"] == nil }
        let refresh = Task { await coordinator.reconcile(["b": "fast", "c": "new"]) }
        try await until { calls.contains("new") }
        first?.resume()
        await refresh.value
        await retry.value
        precondition(coordinator.states["a"] == nil && coordinator.states["c"] != nil,
                     "Retry restored an obsolete phone inventory")
        precondition(calls.sorted() == ["fast", "new", "slow"], "Unrelated phones restarted or a stale runner launched")
        await coordinator.retry("b")
        try await until { calls.count == 4 }
        precondition(calls.last == "fast" && coordinator.states["c"] != nil, "Retry was not scoped to its phone")
        await coordinator.reconcile(["b": "fast", "alias": "fast"])
        precondition(coordinator.states.isEmpty && calls.count == 4, "One physical phone received two runner sessions")
        await coordinator.reconcile([:])
        print("Runner coordinator tests passed (independent startup, retry during removal, duplicate device rejection)")
    }

    static func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Runner coordinator did not reach the expected state")
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
