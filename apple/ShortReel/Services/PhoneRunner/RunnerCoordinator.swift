import Foundation
import Observation

@Observable @MainActor
final class RunnerCoordinator {
    private(set) var states: [String: RunnerState] = [:]
    @ObservationIgnored private var supervisors: [String: RunnerSupervisor] = [:]
    @ObservationIgnored private var watchers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var clients: [String: RunnerClient] = [:]
    @ObservationIgnored private var ports: [String: UInt16] = [:]
    @ObservationIgnored private var deviceUDIDs: [String: String] = [:]
    @ObservationIgnored private var requested: [String: String] = [:]
    @ObservationIgnored private var stopping: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let prepare: (String) async throws -> RunnerSupervisor.Configuration
    @ObservationIgnored var onAvailabilityChanged: ((String) -> Void)?

    init(prepare: @escaping (String) async throws -> RunnerSupervisor.Configuration = RunnerCoordinator.prepareRunner) {
        self.prepare = prepare
    }

    func client(for identifier: String) -> RunnerClient? {
        guard case .ready = states[identifier] else { return nil }
        return clients[identifier]
    }

    func status(for identifier: String) -> String {
        switch states[identifier] {
        case .starting: "Starting iPhone runner…"
        case .ready: "iPhone runner connected"
        case .restarting(let attempt): "Reconnecting iPhone runner (\(attempt))…"
        case .failed(let reason): reason
        case nil: "Connect and trust this iPhone over USB."
        }
    }

    func reconcile(_ devices: [String: String]) async {
        // Reconcile and Retry may interleave while a tunnel is stopping. Only
        // the newest inventory can authorize a new runner, even after an await.
        let registrations = Dictionary(grouping: devices, by: \.value)
        requested = devices.filter { registrations[$0.value]?.count == 1 }
        for (identifier, udid) in deviceUDIDs where requested[identifier] != udid {
            beginStop(identifier)
        }
        startMissing()
        for task in Array(stopping.values) { await task.value }
    }

    private func startMissing() {
        for (identifier, udid) in requested where deviceUDIDs[identifier] == nil && !deviceUDIDs.values.contains(udid) {
            deviceUDIDs[identifier] = udid
            states[identifier] = .starting
            watchers[identifier] = Task { [weak self] in
                guard let self else { return }
                do {
                    var configuration = try await self.prepare(udid)
                    try Task.checkCancellation()
                    let used = Set(self.ports.values)
                    guard let port = (UInt16(18700)...UInt16(18800)).first(where: { !used.contains($0) }) else {
                        throw SetupError("No free runner ports.")
                    }
                    self.ports[identifier] = port
                    configuration.localPort = port
                    let supervisor = RunnerSupervisor(configuration: configuration)
                    self.supervisors[identifier] = supervisor
                    self.clients[identifier] = RunnerClient(port: port)
                    await supervisor.start()
                    for await state in supervisor.states {
                        guard !Task.isCancelled else { break }
                        let wasReady = self.client(for: identifier) != nil
                        self.states[identifier] = state
                        if wasReady != (self.client(for: identifier) != nil) {
                            self.onAvailabilityChanged?(identifier)
                        }
                    }
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled else { return }
                    self.states[identifier] = .failed(reason: error.localizedDescription)
                }
            }
        }
    }

    private static func prepareRunner(_ udid: String) async throws -> RunnerSupervisor.Configuration {
        let processes = SystemProcessRunner()
        let mode = try await processes.runChecked(.init(executable: "ios", arguments: ["devmode", "get", "--udid", udid]))
        let enabled = (try? JSONSerialization.jsonObject(with: Data(mode.stdout.utf8))) as? [String: Bool]
        guard enabled?["DeveloperModeEnabled"] == true else {
            throw SetupError("Enable Developer Mode in this iPhone’s Privacy & Security settings, restart, and confirm Enable. Then retry the runner.")
        }
        guard let resources = Bundle.main.resourceURL else { throw SetupError("Runner resources are missing.") }
        let folder = resources.appending(path: "PhoneRunner")
        let app = folder.appending(path: "ShortReelRunner.app")
        let tests = folder.appending(path: "ShortReelRunnerUITests-Runner.app")
        for product in [app, tests] {
            guard FileManager.default.fileExists(atPath: product.appending(path: "embedded.mobileprovision").path) else {
                throw SetupError("Signed iPhone runner is missing. Run bun scripts/runner.ts with SHORTREEL_DEVELOPMENT_TEAM set, then rebuild ShortReel.")
            }
        }
        var configuration = RunnerSupervisor.Configuration(udid: udid)
        configuration.runnerProductPath = app
        configuration.uitestRunnerProductPath = tests
        return configuration
    }

    func retry(_ identifier: String) async {
        guard requested[identifier] != nil else { return }
        beginStop(identifier)
        await stopping[identifier]?.value
    }

    func stopAll() async {
        await reconcile([:])
        await GoIosTunnelDaemon.shared.stop()
    }

    private func beginStop(_ identifier: String) {
        guard stopping[identifier] == nil, deviceUDIDs[identifier] != nil else { return }
        let wasReady = client(for: identifier) != nil
        let watcher = watchers.removeValue(forKey: identifier)
        watcher?.cancel()
        let supervisor = supervisors.removeValue(forKey: identifier)
        clients[identifier] = nil
        states[identifier] = nil
        // Hold the port and UDID until both the watcher and its forwarder exit.
        stopping[identifier] = Task {
            await watcher?.value
            await supervisor?.stop()
            ports[identifier] = nil
            deviceUDIDs[identifier] = nil
            stopping[identifier] = nil
            startMissing()
        }
        if wasReady { onAvailabilityChanged?(identifier) }
    }

    private struct SetupError: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
