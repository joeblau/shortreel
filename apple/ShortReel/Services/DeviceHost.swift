import Foundation

@MainActor
enum KeyboardTyping {
    static func run(
        _ text: String,
        typeCharacter: (Character) async throws -> Void,
        sleep: (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) async throws {
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            try Task.checkCancellation()
            try await typeCharacter(character)
            try Task.checkCancellation()
            guard index < characters.count - 1 else { continue }
            let pause: ClosedRange<Double>
            if character.isWhitespace { pause = 0.18...0.32 }
            else if character.isPunctuation { pause = 0.22...0.40 }
            else { pause = 0.06...0.16 }
            try await sleep(random(pause))
        }
    }
}

struct DeviceDescriptor: Sendable, Hashable {
    var identifier: String
    var name: String
    var transport: DeviceTransport
}

struct NormalizedPoint: Sendable, Hashable {
    var x: Double
    var y: Double
}

enum DeviceKeyboardKey: String, CaseIterable, Sendable {
    case home, search, selectAll, addressBar, enter, escape, backspace, tab
    case space, shiftTab, deleteForward, arrowUp, arrowDown, arrowLeft, arrowRight, copy, cut, paste, undo, redo
}

enum DeviceHostEvent: Sendable {
    case discovered(DeviceDescriptor)
    case connectionChanged(identifier: String, state: DeviceConnectionState)
    case addressLearned(identifier: String, address: String)
}

/// Channel closure, peer loss and a failed connect can all report the same
/// outage. Only an actual attempt consumes another slot in the retry budget.
@MainActor
final class DeviceReconnectScheduler {
    private var attempts: [String: Int] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private let sleep: @Sendable (Duration) async throws -> Void

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    func reset(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        attempts[id] = nil
    }

    func schedule(_ id: String, retry: @escaping @MainActor () async -> Void) {
        let attempt = attempts[id, default: 0]
        guard timers[id] == nil, attempt < 5 else { return }
        timers[id] = Task { [weak self, sleep] in
            do { try await sleep(.seconds(1 << attempt)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            timers[id] = nil
            attempts[id] = attempt + 1
            await retry()
        }
    }
}

@MainActor
protocol DeviceHost: AnyObject {
    var events: AsyncStream<DeviceHostEvent> { get }

    func prepareForPairing() throws
    func connect(_ device: DeviceDescriptor) async throws
    func disconnect(_ device: DeviceDescriptor)

    func canAutoConnect(_ device: DeviceDescriptor) -> Bool

    func tap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws
    func swipe(from start: NormalizedPoint, to end: NormalizedPoint, on device: DeviceDescriptor) async throws
    func doubleTap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws
    func longPress(_ point: NormalizedPoint, seconds: Double, on device: DeviceDescriptor) async throws
    func drag(from start: NormalizedPoint, to end: NormalizedPoint, duration: Double, pressDuration: Double, holdDuration: Double, on device: DeviceDescriptor) async throws
    func type(_ text: String, on device: DeviceDescriptor) async throws
    func pressKey(_ key: DeviceKeyboardKey, on device: DeviceDescriptor) async throws
    func openAssistiveTouchMenu(on device: DeviceDescriptor) async throws
    func openAppSwitcher(on device: DeviceDescriptor) async throws
}

extension DeviceHost {
    func doubleTap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Double tap is unavailable for this device.")
    }
    func longPress(_ point: NormalizedPoint, seconds: Double, on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Long press is unavailable for this device.")
    }
    func drag(from start: NormalizedPoint, to end: NormalizedPoint, duration: Double, pressDuration: Double, holdDuration: Double, on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Timed drag is unavailable for this device.")
    }
    func prepareForPairing() throws {}
    func canAutoConnect(_ device: DeviceDescriptor) -> Bool { false }
    func openAssistiveTouchMenu(on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Opening AssistiveTouch is unavailable for this device.")
    }
    func openAppSwitcher(on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Opening the App Switcher is unavailable for this device.")
    }
    func pressKey(_ key: DeviceKeyboardKey, on device: DeviceDescriptor) async throws {
        throw DeviceHostError.unsupportedInput("Keyboard commands are unavailable for this device.")
    }
}

enum DeviceHostError: Error, LocalizedError {
    case notConnected(String)
    case connectionTimedOut(String)
    case unsupportedInput(String)

    var errorDescription: String? {
        switch self {
        case .notConnected(let name): "\(name) is not connected"
        case .connectionTimedOut(let name): "\(name) did not open its Bluetooth control channels. On the iPhone, enable AssistiveTouch and select this Mac under Devices › Bluetooth Devices."
        case .unsupportedInput(let message): message
        }
    }
}

@MainActor
final class SimulatedDeviceHost: DeviceHost {
    let events: AsyncStream<DeviceHostEvent>
    private let continuation: AsyncStream<DeviceHostEvent>.Continuation
    private var connected: Set<String> = []

    init() {
        let (stream, continuation) = AsyncStream<DeviceHostEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
    }

    func connect(_ device: DeviceDescriptor) async throws {
        continuation.yield(.connectionChanged(identifier: device.identifier, state: .pairing))
        try await Task.sleep(for: .seconds(Double.random(in: 1...2.5)))
        connected.insert(device.identifier)
        continuation.yield(.connectionChanged(identifier: device.identifier, state: .connected))
    }

    func disconnect(_ device: DeviceDescriptor) {
        connected.remove(device.identifier)
        continuation.yield(.connectionChanged(identifier: device.identifier, state: .disconnected))
    }

    func tap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try await Task.sleep(for: .milliseconds(120))
    }

    func swipe(from start: NormalizedPoint, to end: NormalizedPoint, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try await Task.sleep(for: .milliseconds(350))
    }

    func type(_ text: String, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try await Task.sleep(for: .milliseconds(40 * text.count))
    }

    private func ensureConnected(_ device: DeviceDescriptor) throws {
        guard connected.contains(device.identifier) else {
            throw DeviceHostError.notConnected(device.name)
        }
    }
}
