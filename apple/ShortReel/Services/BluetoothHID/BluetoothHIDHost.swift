import CoreBluetooth
import Foundation
@preconcurrency import IOBluetooth
import OSLog

private let log = Logger(subsystem: "com.joeblau.shortreel", category: "BluetoothHID")

@MainActor
final class BluetoothHIDHost: DeviceHost {
    let events: AsyncStream<DeviceHostEvent>
    private let continuation: AsyncStream<DeviceHostEvent>.Continuation
    private let bridge = CBHIDBridge()

    private var started = false
    private var waiting: Set<String> = []
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]
    private var connectionTimeouts: [String: Task<Void, Never>] = [:]
    private var identifiersByAddress: [String: String] = [:]
    private var addressesByIdentifier: [String: String] = [:]
    private var liveAddresses: Set<String> = []
    private var connectionIDs: [String: UUID] = [:]
    @TaskLocal private static var expectedConnection: UUID?
    @TaskLocal private static var isFastInteractive = false

    func connectionID(for device: DeviceDescriptor) -> UUID? {
        guard let address = normalizedAddress(for: device), liveAddresses.contains(address),
              addressesByIdentifier[device.identifier] == address else { return nil }
        return connectionIDs[address]
    }

    func dispatch(_ action: PhonePromptAction, on device: DeviceDescriptor) async throws {
        guard let connection = connectionID(for: device) else { throw DeviceHostError.notConnected(device.name) }
        try await Self.$expectedConnection.withValue(connection) {
            try await Self.$isFastInteractive.withValue(true) {
                try await DevicePromptExecutor.dispatchInteractive(action, using: self, on: device)
            }
        }
    }

    init() {
        let (stream, continuation) = AsyncStream<DeviceHostEvent>.makeStream()
        self.events = stream
        self.continuation = continuation

        bridge.onLog = { message in log.info("\(message, privacy: .public)") }
        bridge.onPeerChannelsChanged = { [weak self] state in
            let address = state.address
            let name = state.name
            let both = state.hasControlChannel && state.hasInterruptChannel
            Task { @MainActor in self?.peerChannelsChanged(address: address, name: name, fullyOpen: both) }
        }
        bridge.onPeerDisconnected = { [weak self] address in
            Task { @MainActor in self?.peerDisconnected(address: address) }
        }
        bridge.onConnectionFailed = { [weak self] address, error in
            Task { @MainActor in
                guard let self, let identifier = self.identifiersByAddress[address] else { return }
                self.failPendingConnection(identifier, error: error)
            }
        }
    }

    func prepareForPairing() throws {
        try ensureStarted()
    }

    func connect(_ device: DeviceDescriptor) async throws {
        try Task.checkCancellation()
        try ensureStarted()
        registerAddress(for: device)
        continuation.yield(.connectionChanged(identifier: device.identifier, state: .pairing))

        guard let address = normalizedAddress(for: device) else {
            continuation.yield(.connectionChanged(identifier: device.identifier, state: .disconnected))
            throw DeviceHostError.notConnected(device.name)
        }
        if liveAddresses.contains(address) {
            continuation.yield(.connectionChanged(identifier: device.identifier, state: .connected))
            return
        }

        waiting.insert(device.identifier)
        guard pending[device.identifier] == nil else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cc: CheckedContinuation<Void, Error>) in
                pending[device.identifier] = cc
                connectionTimeouts[device.identifier] = Task { [weak self] in
                    for _ in 0..<180 {
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        guard let self, self.pending[device.identifier] != nil else { return }
                        do { try self.ensureBluetoothPermission() }
                        catch {
                            self.failPendingConnection(device.identifier, error: error)
                            return
                        }
                    }
                    self?.failPendingConnection(device.identifier,
                        error: DeviceHostError.connectionTimedOut(device.name))
                }
                bridge.requestConnection(address: address)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.failPendingConnection(device.identifier, error: CancellationError())
            }
        }
    }

    func disconnect(_ device: DeviceDescriptor) {
        connectionTimeouts.removeValue(forKey: device.identifier)?.cancel()
        waiting.remove(device.identifier)
        if let cc = pending.removeValue(forKey: device.identifier) {
            cc.resume(throwing: DeviceHostError.notConnected(device.name))
        }
        if let address = addressesByIdentifier[device.identifier] {
            liveAddresses.remove(address)
            bridge.disconnectPeer(withAddress: address)
        }
        continuation.yield(.connectionChanged(identifier: device.identifier, state: .disconnected))
    }

    func canAutoConnect(_ device: DeviceDescriptor) -> Bool {
        guard let address = normalizedAddress(for: device) else { return false }
        return IOBluetoothDevice(addressString: Self.format(address: address))?.isPaired() ?? false
    }

    func tap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        let fast = Self.isFastInteractive
        defer { try? send(mouseReport(buttons: 0, point: point), to: device) }
        try send(mouseReport(buttons: 0, point: point), to: device)
        try await Task.sleep(for: .milliseconds(fast ? 25 : 100))
        try Task.checkCancellation()
        try send(mouseReport(buttons: 1, point: point), to: device)
        try await Task.sleep(for: .milliseconds(fast ? 45 : 120))
        try send(mouseReport(buttons: 0, point: point), to: device)
    }

    func openAssistiveTouchMenu(on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        let fast = Self.isFastInteractive
        let point = NormalizedPoint(x: 0.5, y: 0.5)
        defer { try? send(mouseReport(buttons: 0, point: point), to: device) }
        try send(mouseReport(buttons: 0, point: point), to: device)
        try send(mouseReport(buttons: 0x02, point: point), to: device)
        try await Task.sleep(for: .milliseconds(fast ? 35 : 60))
        try Task.checkCancellation()
        try send(mouseReport(buttons: 0, point: point), to: device)
    }

    func testPointer(on device: DeviceDescriptor, targetMatches: () -> Bool) async throws {
        for point in [NormalizedPoint(x: 0.25, y: 0.25), NormalizedPoint(x: 0.75, y: 0.75), NormalizedPoint(x: 0.5, y: 0.5)] {
            try ensureConnected(device)
            guard targetMatches() else {
                throw DeviceHostError.unsupportedInput("The selected phone and its connection could not be verified. Refresh screens and check the phone name.")
            }
            try send(mouseReport(buttons: 0, point: point), to: device)
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    func swipe(from start: NormalizedPoint, to end: NormalizedPoint, on device: DeviceDescriptor) async throws {
        try await drag(from: start, to: end, duration: Self.isFastInteractive ? 0.22 : 0.3,
                       pressDuration: 0, holdDuration: 0, on: device)
    }

    func doubleTap(_ point: NormalizedPoint, on device: DeviceDescriptor) async throws {
        try await tap(point, on: device)
        try await Task.sleep(for: .milliseconds(Self.isFastInteractive ? 45 : 90))
        try Task.checkCancellation()
        try await tap(point, on: device)
    }

    func longPress(_ point: NormalizedPoint, seconds: Double, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        guard seconds.isFinite, (0.2...3).contains(seconds),
              [point.x, point.y].allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw DeviceHostError.unsupportedInput("Invalid long-press coordinates or duration.")
        }
        defer { try? send(mouseReport(buttons: 0, point: point), to: device) }
        try send(mouseReport(buttons: 0, point: point), to: device)
        try await Task.sleep(for: .milliseconds(Self.isFastInteractive ? 30 : 80))
        try Task.checkCancellation()
        try send(mouseReport(buttons: 1, point: point), to: device)
        try await Task.sleep(for: .seconds(seconds))
    }

    func drag(from start: NormalizedPoint, to end: NormalizedPoint, duration: Double,
              pressDuration: Double, holdDuration: Double, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        guard [start.x, start.y, end.x, end.y].allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              start != end, duration.isFinite, (0.1...3).contains(duration),
              pressDuration.isFinite, (0...3).contains(pressDuration),
              holdDuration.isFinite, (0...3).contains(holdDuration) else {
            throw DeviceHostError.unsupportedInput("Invalid drag coordinates or timing.")
        }
        try await HIDPointerDrag.run(from: start, to: end, duration: duration,
                                     pressDuration: pressDuration, holdDuration: holdDuration,
                                     prePressSettle: Self.isFastInteractive ? 0.03 : 0.08) { down, point in
            try self.send(self.mouseReport(buttons: down ? 1 : 0, point: point), to: device)
        }
    }

    func type(_ text: String, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        guard text.allSatisfy({ HIDKeyMap.lookup($0) != nil }) else {
            throw DeviceHostError.unsupportedInput("This keyboard currently supports English letters, numbers, and punctuation. The text contains an unsupported character.")
        }
        defer { try? send(keyboardReport(modifiers: 0, keycode: 0), to: device) }
        if Self.isFastInteractive {
            let characters = Array(text)
            for (index, character) in characters.enumerated() {
                try Task.checkCancellation()
                guard let key = HIDKeyMap.lookup(character) else { continue }
                try send(keyboardReport(modifiers: key.shift ? 0x02 : 0, keycode: key.code), to: device)
                try await Task.sleep(for: .milliseconds(18))
                try send(keyboardReport(modifiers: 0, keycode: 0), to: device)
                if index < characters.count - 1 {
                    try await Task.sleep(for: .milliseconds(18))
                }
            }
            return
        }
        try await KeyboardTyping.run(text) { character in
            try Task.checkCancellation()
            guard let key = HIDKeyMap.lookup(character) else { return }
            try send(keyboardReport(modifiers: key.shift ? 0x02 : 0, keycode: key.code), to: device)
            try await Task.sleep(for: .milliseconds(Int.random(in: 35...75)))
            try send(keyboardReport(modifiers: 0, keycode: 0), to: device)
        }
    }

    func pressKey(_ key: DeviceKeyboardKey, on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        let code: UInt8
        let modifiers: UInt8
        switch key {
        case .home:
            try await goHome(on: device)
            return
        case .search: (code, modifiers) = (0x2C, 0x08)
        case .selectAll: (code, modifiers) = (0x04, 0x08)
        case .addressBar: (code, modifiers) = (0x0F, 0x08)
        case .enter: (code, modifiers) = (0x28, 0)
        case .escape: (code, modifiers) = (0x29, 0)
        case .backspace: (code, modifiers) = (0x2A, 0)
        case .tab: (code, modifiers) = (0x2B, 0)
        case .shiftTab: (code, modifiers) = (0x2B, 0x02)
        case .space: (code, modifiers) = (0x2C, 0)
        case .deleteForward: (code, modifiers) = (0x4C, 0)
        case .arrowRight: (code, modifiers) = (0x4F, 0)
        case .arrowLeft: (code, modifiers) = (0x50, 0)
        case .arrowDown: (code, modifiers) = (0x51, 0)
        case .arrowUp: (code, modifiers) = (0x52, 0)
        case .copy: (code, modifiers) = (0x06, 0x08)
        case .cut: (code, modifiers) = (0x1B, 0x08)
        case .paste: (code, modifiers) = (0x19, 0x08)
        case .undo: (code, modifiers) = (0x1D, 0x08)
        case .redo: (code, modifiers) = (0x1D, 0x0A)
        }
        defer { try? send(keyboardReport(modifiers: 0, keycode: 0), to: device) }
        try send(keyboardReport(modifiers: modifiers, keycode: code), to: device)
        try await Task.sleep(for: .milliseconds(Self.isFastInteractive ? 25 : 40))
        try send(keyboardReport(modifiers: 0, keycode: 0), to: device)
    }

    private func goHome(on device: DeviceDescriptor) async throws {
        // Apps that defer the bottom edge (TikTok) treat the first swipe as revealing the home indicator.
        try await homeSwipe(on: device)
        try await Task.sleep(for: .milliseconds(250))
        try await homeSwipe(on: device)
    }

    private func homeSwipe(on device: DeviceDescriptor) async throws {
        try Task.checkCancellation()
        let start = NormalizedPoint(x: 0.5, y: 0.99)
        let end = NormalizedPoint(x: 0.5, y: 0.01)
        var lastPoint = start
        defer { try? send(mouseReport(buttons: 0, point: lastPoint), to: device) }

        try send(mouseReport(buttons: 0, point: start), to: device)
        try await Task.sleep(for: .milliseconds(100))
        try send(mouseReport(buttons: 1, point: start), to: device)
        try await Task.sleep(for: .milliseconds(500))

        let steps = 35
        for step in 1...steps {
            try await Task.sleep(for: .milliseconds(20))
            try Task.checkCancellation()
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            let point = NormalizedPoint(x: start.x, y: start.y + (end.y - start.y) * eased)
            try send(mouseReport(buttons: 1, point: point), to: device)
            lastPoint = point
        }
        try send(mouseReport(buttons: 0, point: end), to: device)
    }

    func openAppSwitcher(on device: DeviceDescriptor) async throws {
        try ensureConnected(device)
        try Task.checkCancellation()
        let start = NormalizedPoint(x: 0.5, y: 1.0)
        let end = NormalizedPoint(x: 0.5, y: 0.55)
        defer { try? send(mouseReport(buttons: 0, point: end), to: device) }

        try send(mouseReport(buttons: 0, point: start), to: device)
        try await Task.sleep(for: .milliseconds(100))
        try send(mouseReport(buttons: 1, point: start), to: device)

        let steps = 18
        for step in 1...steps {
            try await Task.sleep(for: .milliseconds(20))
            try Task.checkCancellation()
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            try send(mouseReport(buttons: 1, point: .init(x: start.x, y: start.y + (end.y - start.y) * eased)), to: device)
        }
        try await Task.sleep(for: .milliseconds(900))
    }

    private func peerChannelsChanged(address: String, name: String, fullyOpen: Bool) {
        if fullyOpen {
            if liveAddresses.insert(address).inserted { connectionIDs[address] = UUID() }
            let identifier: String
            if let known = resolveIdentifier(for: address) {
                identifier = known
            } else {
                guard address.count == 12, address.allSatisfy(\.isHexDigit) else { return }
                identifier = Self.format(address: address)
                continuation.yield(.discovered(DeviceDescriptor(identifier: identifier,
                    name: name.isEmpty ? "iPhone" : name, transport: .bluetoothHID)))
            }
            identifiersByAddress[address] = identifier
            addressesByIdentifier[identifier] = address
            waiting.remove(identifier)
            continuation.yield(.connectionChanged(identifier: identifier, state: .connected))
            pending.removeValue(forKey: identifier)?.resume()
            connectionTimeouts.removeValue(forKey: identifier)?.cancel()
        } else if liveAddresses.contains(address) {
            liveAddresses.remove(address)
            if let identifier = identifiersByAddress[address] {
                continuation.yield(.connectionChanged(identifier: identifier, state: .disconnected))
            }
        }
    }

    private func peerDisconnected(address: String) {
        liveAddresses.remove(address)
        guard let identifier = identifiersByAddress[address] else { return }
        if waiting.contains(identifier) { return }
        continuation.yield(.connectionChanged(identifier: identifier, state: .disconnected))
    }

    private func resolveIdentifier(for address: String) -> String? {
        identifiersByAddress[address]
    }

    private func send(_ report: [UInt8], to device: DeviceDescriptor) throws {
        guard let address = addressesByIdentifier[device.identifier] ?? normalizedAddress(for: device) else {
            throw DeviceHostError.notConnected(device.name)
        }
        if let expected = Self.expectedConnection, connectionID(for: device) != expected {
            throw DeviceHostError.notConnected(device.name)
        }
        do {
            try bridge.sendReport(Data(report), toPeerWithAddress: address)
        } catch {
            liveAddresses.remove(address)
            continuation.yield(.connectionChanged(identifier: device.identifier, state: .disconnected))
            throw error
        }
    }

    private func mouseReport(buttons: UInt32, point: NormalizedPoint) -> [UInt8] {
        func axis(_ value: Double) -> (UInt8, UInt8) {
            let scaled = UInt16(max(0, min(1, value)) * 32767)
            return (UInt8(scaled & 0xFF), UInt8(scaled >> 8))
        }
        let (xLo, xHi) = axis(point.x)
        let (yLo, yHi) = axis(point.y)
        return [
            0xA1, 0x02,
            UInt8(buttons & 0xFF), UInt8((buttons >> 8) & 0xFF),
            UInt8((buttons >> 16) & 0xFF), UInt8((buttons >> 24) & 0xFF),
            xLo, xHi, yLo, yHi,
        ]
    }

    private func keyboardReport(modifiers: UInt8, keycode: UInt8) -> [UInt8] {
        [0xA1, 0x01, modifiers, 0x00, keycode, 0x00, 0x00, 0x00, 0x00, 0x00]
    }

    private func ensureStarted() throws {
        try ensureBluetoothPermission()
        guard !started else { return }
        let name = Host.current().localizedName ?? "ShortReel"
        do {
            try bridge.start(withServiceName: name, serviceRecord: HIDServiceRecord.makeRecord(serviceName: name))
        } catch {
            throw error
        }
        started = true
        try ensureBluetoothPermission()
    }

    private func ensureConnected(_ device: DeviceDescriptor) throws {
        try ensureBluetoothPermission()
        let address = addressesByIdentifier[device.identifier] ?? normalizedAddress(for: device)
        guard let address, liveAddresses.contains(address) else {
            throw DeviceHostError.notConnected(device.name)
        }
    }

    private func ensureBluetoothPermission() throws {
        let message: String
        switch CBManager.authorization {
        case .denied:
            message = "Bluetooth access is disabled for ShortReel. Allow ShortReel in System Settings → Privacy & Security → Bluetooth, then reconnect."
        case .restricted:
            message = "Bluetooth access is restricted on this Mac. Ask your Mac administrator to allow Bluetooth for ShortReel, then reconnect."
        case .notDetermined, .allowedAlways:
            return
        @unknown default:
            message = "macOS could not confirm Bluetooth permission for ShortReel. Check System Settings → Privacy & Security → Bluetooth, then reconnect."
        }
        throw NSError(domain: "ShortReel.BluetoothPermission", code: CBManager.authorization.rawValue,
                      userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func failPendingConnection(_ identifier: String, error: Error) {
        guard let pending = pending.removeValue(forKey: identifier) else { return }
        waiting.remove(identifier)
        connectionTimeouts.removeValue(forKey: identifier)?.cancel()
        if let address = addressesByIdentifier[identifier] {
            bridge.cancelConnectionRequest(address: address)
        }
        continuation.yield(.connectionChanged(identifier: identifier, state: .disconnected))
        pending.resume(throwing: error)
    }

    private func registerAddress(for device: DeviceDescriptor) {
        guard let address = normalizedAddress(for: device) else { return }
        identifiersByAddress[address] = device.identifier
        addressesByIdentifier[device.identifier] = address
    }

    private func normalizedAddress(for device: DeviceDescriptor) -> String? {
        let raw = device.identifier
        guard raw.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == ":" || $0 == "-") }) else { return nil }
        let normalized = raw.lowercased().filter(\.isHexDigit)
        return normalized.count == 12 ? normalized : nil
    }

    private static func format(address: String) -> String {
        stride(from: 0, to: min(address.count, 12), by: 2)
            .map { address.dropFirst($0).prefix(2).uppercased() }
            .joined(separator: ":")
    }
}

enum HIDKeyMap {
    struct Key { var code: UInt8; var shift: Bool }

    static func lookup(_ character: Character) -> Key? {
        if let code = letters[character.lowercased().first ?? character] {
            let shift = character.isUppercase
            return Key(code: code, shift: shift)
        }
        return symbols[character]
    }

    private static let letters: [Character: UInt8] = {
        var map: [Character: UInt8] = [:]
        for (index, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            map[letter] = UInt8(0x04 + index)
        }
        return map
    }()

    private static let symbols: [Character: Key] = [
        "1": Key(code: 0x1E, shift: false), "!": Key(code: 0x1E, shift: true),
        "2": Key(code: 0x1F, shift: false), "@": Key(code: 0x1F, shift: true),
        "3": Key(code: 0x20, shift: false), "#": Key(code: 0x20, shift: true),
        "4": Key(code: 0x21, shift: false), "$": Key(code: 0x21, shift: true),
        "5": Key(code: 0x22, shift: false), "%": Key(code: 0x22, shift: true),
        "6": Key(code: 0x23, shift: false), "^": Key(code: 0x23, shift: true),
        "7": Key(code: 0x24, shift: false), "&": Key(code: 0x24, shift: true),
        "8": Key(code: 0x25, shift: false), "*": Key(code: 0x25, shift: true),
        "9": Key(code: 0x26, shift: false), "(": Key(code: 0x26, shift: true),
        "0": Key(code: 0x27, shift: false), ")": Key(code: 0x27, shift: true),
        "\n": Key(code: 0x28, shift: false),
        " ": Key(code: 0x2C, shift: false),
        "-": Key(code: 0x2D, shift: false), "_": Key(code: 0x2D, shift: true),
        "=": Key(code: 0x2E, shift: false), "+": Key(code: 0x2E, shift: true),
        "[": Key(code: 0x2F, shift: false), "{": Key(code: 0x2F, shift: true),
        "]": Key(code: 0x30, shift: false), "}": Key(code: 0x30, shift: true),
        "\\": Key(code: 0x31, shift: false), "|": Key(code: 0x31, shift: true),
        ";": Key(code: 0x33, shift: false), ":": Key(code: 0x33, shift: true),
        "'": Key(code: 0x34, shift: false), "\"": Key(code: 0x34, shift: true),
        "`": Key(code: 0x35, shift: false), "~": Key(code: 0x35, shift: true),
        ",": Key(code: 0x36, shift: false), "<": Key(code: 0x36, shift: true),
        ".": Key(code: 0x37, shift: false), ">": Key(code: 0x37, shift: true),
        "/": Key(code: 0x38, shift: false), "?": Key(code: 0x38, shift: true),
    ]
}
