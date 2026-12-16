import Foundation
import Observation
import os
import SwiftData

@Observable
@MainActor
final class DeviceManager {
    private let container: ModelContainer
    private let bluetoothHost: any DeviceHost
    private let usbHost: any DeviceHost
    private var listeners: [Task<Void, Never>] = []
    let discovery = BluetoothDiscovery()
    let phoneSetup = USBPhoneSetup()
    let phoneRunners = RunnerCoordinator()
    private(set) var connectionErrors: [String: String] = [:]
    private(set) var controlTestStatus: [String: String] = [:]
    private(set) var autoLockStatus: [String: String] = [:]
    private var autoLockRuns: Set<String> = []
    private(set) var activeStages: [String: String] = [:]
    private var promptSessions: [String: DevicePromptSession] = [:]
    @ObservationIgnored private var interactionPlanners: [String: PhoneInteractionPlanner] = [:]
    private(set) var groupRun: PhoneGroupRun?
    private var pointerTests: Set<String> = []
    private(set) var directInputErrors: [String: String] = [:]
    private(set) var directInputStatus: [String: String] = [:]
    @ObservationIgnored var runnerProvider: ((DeviceDescriptor) -> (any PhoneRunnerServing)?)?
    private(set) var attachedPhoneIDs: [String: String] = [:]
    private var manualDisconnects: Set<String> = []
    private let reconnects = DeviceReconnectScheduler()
    private let screenReconnects = DeviceReconnectScheduler()
    @ObservationIgnored private var usbWatchTask: Task<Void, Never>?
    private var autoSetupAttempts: [String: Date] = [:]
    @ObservationIgnored private var autoSetupInFlight: Set<String> = []
    @ObservationIgnored private var screenServices: [String: PhoneScreenCaptureService] = [:]
    @ObservationIgnored private var screenOwners: [String: String] = [:]
    @ObservationIgnored private var screenPhoneIDs: [String: String] = [:]
    @ObservationIgnored private var automaticScreens: Set<String> = []
    @ObservationIgnored private var screenConnectionAttempts: [String: UUID] = [:]
    @ObservationIgnored private var screenConnectionStops: [String: UUID] = [:]
    @ObservationIgnored private var screenRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var screenRefreshRequested = false
    private var disabledScreenAutoConnections: Set<String> = []
    private(set) var screenConnectionErrors: [String: String] = [:]
    private(set) var verifiedScreens: [String: String] = [:]
    var visionProvider: PhoneVisionProvider = .defaultProvider {
        didSet {
            guard visionProvider != oldValue else { return }
            UserDefaults.standard.set(visionProvider.rawValue, forKey: PhoneVisionProvider.preferenceKey)
            for session in promptSessions.values where session.isRunning {
                session.cancel(because: "Stopped because the screen planner changed. Run the request again to use the selected planner.")
            }
            for planner in interactionPlanners.values { planner.close() }
            prepareVisionProvider()
        }
    }

    private var visionModels = UserDefaults.standard.dictionary(forKey: PhoneVisionProvider.modelPreferenceKey) as? [String: String] ?? [:]

    var showChainOfThought: Bool = UserDefaults.standard.bool(forKey: PhoneThoughtBuffer.showChainOfThoughtKey) {
        didSet {
            guard showChainOfThought != oldValue else { return }
            UserDefaults.standard.set(showChainOfThought, forKey: PhoneThoughtBuffer.showChainOfThoughtKey)
        }
    }

    private var warmUpContractStore: WarmUpContractStore?
    func warmUpContracts() -> WarmUpContractStore? {
        if let warmUpContractStore { return warmUpContractStore }
        guard let store = WarmUpContractStore.bundled() else { return nil }
        warmUpContractStore = store
        return store
    }

    var visionModel: String {
        get { visionModel(for: visionProvider) }
        set { setVisionModel(newValue, for: visionProvider) }
    }

    func visionModel(for provider: PhoneVisionProvider) -> String {
        if let saved = visionModels[provider.rawValue], PhoneVisionProvider.isValidModel(saved) { return saved }
        return provider.defaultModel ?? ""
    }

    func setVisionModel(_ newValue: String, for provider: PhoneVisionProvider) {
        let model = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider.defaultModel != nil, PhoneVisionProvider.isValidModel(model), model != visionModel(for: provider) else { return }
        visionModels[provider.rawValue] = model
        UserDefaults.standard.set(visionModels, forKey: PhoneVisionProvider.modelPreferenceKey)
        guard provider == visionProvider else { return }
        for session in promptSessions.values where session.isRunning {
            session.cancel(because: "Stopped because the model changed. Run the request again to use the selected model.")
        }
        for planner in interactionPlanners.values { planner.close() }
    }

    func prepareVisionProvider() {
        if visionProvider == .uiTars { LocalUITarsServer.shared.ensureRunning() }
    }

    var visionUnavailabilityReason: String? {
        switch visionProvider {
        case .uiTars: UITarsPhonePlanner.unavailabilityReason
        case .codex: CodexPhonePlanner.unavailabilityReason
        case .claude: ClaudePhonePlanner.unavailabilityReason
        case .onDevice: PhoneVisionClient.unavailabilityReason
        }
    }

    var isAnyPromptRunning: Bool { promptSessions.values.contains(where: \.isRunning) }

    var groupProgress: PhoneGroupRun.Progress? { groupRun?.progress(in: promptSessions) }

    func runGroup(_ prompt: String, on devices: [Device], profiles: [String: PersonaProfile]) {
        guard groupProgress?.running ?? 0 == 0 else { return }
        var targets: [String: DevicePromptSession] = [:]
        for device in devices where device.isLive {
            targets[device.identifier] = promptSession(for: device)
        }
        groupRun = PhoneGroupRun(prompt: prompt, targets: targets, profiles: profiles)
    }

    func stopGroup() {
        groupRun?.stop(in: promptSessions)
    }

    func activity(for device: Device) -> DeviceActivity? {
        let session = promptSession(for: device)
        if session.isRunning {
            if let workflow = session.activeEntry?.workflow { return .stage(workflow.title) }
            return .agent
        }
        if let stage = activeStages[device.identifier] { return .stage(stage) }
        if autoLockRuns.contains(device.identifier) { return .autoLock }
        return nil
    }

    func setActiveStage(_ name: String?, for device: Device) {
        activeStages[device.identifier] = name
    }

    var availableVisionProviders: [PhoneVisionProvider] {
        PhoneVisionProvider.allCases.filter { $0 == visionProvider || isVisionProviderInstalled($0) }
    }

    func isVisionProviderInstalled(_ provider: PhoneVisionProvider) -> Bool {
        switch provider {
        case .uiTars: true
        case .codex: CodexPhonePlanner.isInstalled
        case .claude: ClaudePhonePlanner.isInstalled
        case .onDevice: true
        }
    }

    init(container: ModelContainer, bluetoothHost: (any DeviceHost)? = nil, usbHost: (any DeviceHost)? = nil) {
        self.container = container
        self.bluetoothHost = bluetoothHost ?? BluetoothHIDHost()
        self.usbHost = usbHost ?? SimulatedDeviceHost()
        self.runnerProvider = { [weak phoneRunners] descriptor in phoneRunners?.client(for: descriptor.identifier) }
        self.phoneRunners.onAvailabilityChanged = { [weak self] identifier in
            self?.promptSessions.removeValue(forKey: identifier)?.retire(because: "The phone’s input connection changed. Run the request again.")
        }

    }

    private var context: ModelContext { container.mainContext }

    func start() {
        guard listeners.isEmpty else { return }
        for host in [bluetoothHost, usbHost] {
            let listener = Task { [weak self, host] in
                for await event in host.events {
                    guard let self else { break }
                    self.handle(event)
                }
            }
            listeners.append(listener)
        }

        do { try bluetoothHost.prepareForPairing() }
        catch { discovery.errorMessage = error.localizedDescription }

        let devices = allDevices()
        for device in devices {
            device.connectionState = .disconnected
        }
        try? context.save()
        for device in devices where device.transport == .usb && canAutoConnect(device) {
            connect(device)
        }

        usbWatchTask = Task { [weak self] in
            var knownUSBInventory: Set<String> = []
            while !Task.isCancelled {
                guard let self else { return }
                await self.phoneSetup.refresh()
                await self.updateUSBAttachments()
                self.refreshPhoneNames()
                self.autoConnectUSBPhones()
                let usbInventory = Set(self.phoneSetup.phones.map {
                    "\($0.id)|\($0.trusted)|\($0.bluetoothAddress ?? "")|\($0.name)"
                })
                if usbInventory != knownUSBInventory {
                    knownUSBInventory = usbInventory
                    await self.refreshDeviceScreens()
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    func shutdown() async {
        usbWatchTask?.cancel()
        await usbWatchTask?.value
        usbWatchTask = nil
        for session in promptSessions.values { session.cancel(because: "ShortReel is quitting.") }
        for planner in interactionPlanners.values { planner.close() }
        interactionPlanners.removeAll()
        LocalUITarsServer.shared.stop()
        await phoneRunners.stopAll()
    }

    func scanForDevices() {
        do {
            try bluetoothHost.prepareForPairing()
            discovery.startScan()
        } catch {
            discovery.errorMessage = error.localizedDescription
        }
    }

    func pair(_ candidate: DiscoveredBluetoothDevice, to persona: Persona?, onPaired: @escaping (Device) -> Void) {
        do {
            try bluetoothHost.prepareForPairing()
        } catch {
            discovery.errorMessage = error.localizedDescription
            return
        }
        discovery.pair(candidate) { [weak self] paired in
            guard let self else { return }
            let existing = self.allDevices().first {
                $0.transport == .bluetoothHID && DiscoveredBluetoothDevice.canonicalAddress($0.identifier) == paired.id
            }
            let device = existing ?? Device(name: paired.name, modelName: "Bluetooth device", transport: .bluetoothHID, identifier: paired.id)
            device.name = paired.name
            if existing == nil { self.context.insert(device) }
            do {
                try self.context.save()
            } catch {
                if existing == nil { self.context.delete(device) }
                self.discovery.errorMessage = "Paired, but couldn’t save the device: \(error.localizedDescription)"
                return
            }
            if let persona, persona.isLive { self.bind(device, to: persona) }
            self.connect(device)
            onPaired(device)
        }
    }

    @discardableResult
    func connectUSBPhone(_ phone: ConnectedUSBPhone, to persona: Persona?, onPaired: @escaping (Device) -> Void) -> Task<Void, Never> {
        Task {
            do {
                let prepared = try await phoneSetup.prepare(phone)
                try Task.checkCancellation()
                guard let address = prepared.bluetoothAddress else {
                    discovery.errorMessage = "The phone did not provide its Bluetooth address. Reconnect the cable and try again."
                    return
                }
                let candidate = DiscoveredBluetoothDevice(id: DiscoveredBluetoothDevice.canonicalAddress(address),
                    name: prepared.name, isPaired: false, isNearby: true)
                pair(candidate, to: persona, onPaired: onPaired)
            } catch is CancellationError {
                return
            } catch {
                discovery.errorMessage = error.localizedDescription
            }
        }
    }

    private func updateUSBAttachments() async {
        let phones = screenPhoneIdentities
        let devices = allDevices().filter { $0.isLive && $0.transport == .bluetoothHID }
        let previous = attachedPhoneIDs
        var current: [String: String] = [:]
        for device in devices {
            let id = device.identifier
            current[id] = PhoneScreenAssociation.attachedPhoneID(for: id, phones: phones, previousID: previous[id])
        }
        guard current != previous else { return }
        attachedPhoneIDs = current
        for device in devices where device.isLive {
            let id = device.identifier
            if previous[id] != nil && current[id] == nil {
                disconnect(device)
                manualDisconnects.remove(id)
                directInputErrors[id] = nil
                directInputStatus[id] = nil
                await stopScreen(for: device, manual: false)
            } else if previous[id] == nil && current[id] != nil && !manualDisconnects.contains(id) && canAutoConnect(device) {
                connect(device)
            }
        }
    }

    private func autoConnectUSBPhones() {
        let phones = phoneSetup.phones
        let present = Set(phones.map(\.id))
        autoSetupAttempts = autoSetupAttempts.filter { present.contains($0.key) }
        autoSetupInFlight.formIntersection(present)
        guard !phones.isEmpty,
              discovery.pairingAddress == nil,
              phoneSetup.preparingIdentifier == nil else { return }
        let registered = allDevices().filter { $0.transport == .bluetoothHID }
        for phone in phones {
            guard phone.trusted, !autoSetupInFlight.contains(phone.id) else { continue }
            if let lastAttempt = autoSetupAttempts[phone.id],
               Date.now.timeIntervalSince(lastAttempt) < 60 { continue }
            if let address = phone.bluetoothAddress,
               let existing = registered.first(where: {
                   DiscoveredBluetoothDevice.canonicalAddress($0.identifier) == DiscoveredBluetoothDevice.canonicalAddress(address)
               }) {
                if manualDisconnects.contains(existing.identifier) || existing.isConnected || bluetoothHost.canAutoConnect(existing.descriptor) { continue }
            }
            autoSetupInFlight.insert(phone.id)
            autoSetupAttempts[phone.id] = .now
            let setup = connectUSBPhone(phone, to: nil) { _ in }
            Task { [weak self] in
                await setup.value
                self?.autoSetupInFlight.remove(phone.id)
            }
            break
        }
    }

    private func host(for transport: DeviceTransport) -> any DeviceHost {
        switch transport {
        case .bluetoothHID: bluetoothHost
        case .usb: usbHost
        }
    }

    func runnerActive(for descriptor: DeviceDescriptor) -> Bool {
        runnerProvider?(descriptor) != nil
    }

    private func inputHost(for device: Device) -> any DeviceHost {
        if let runner = runnerProvider?(device.descriptor) {
            return RunnerDeviceHost(runner: runner)
        }
        return host(for: device.transport)
    }

    func connect(_ device: Device) {
        guard device.connectionState == .disconnected else { return }
        reconnects.reset(device.identifier)
        manualDisconnects.remove(device.identifier)
        startConnection(device)
    }

    private func startConnection(_ device: Device) {
        connectionErrors[device.identifier] = nil
        device.connectionState = .pairing
        let descriptor = device.descriptor
        let host = host(for: device.transport)
        Task {
            do {
                try await host.connect(descriptor)
            } catch {
                guard device.isLive, device.identifier == descriptor.identifier, !device.isConnected,
                      !manualDisconnects.contains(descriptor.identifier) else { return }
                connectionErrors[descriptor.identifier] = error.localizedDescription
                handle(.connectionChanged(identifier: descriptor.identifier, state: .disconnected))
            }
        }
    }

    func disconnect(_ device: Device) {
        manualDisconnects.insert(device.identifier)
        reconnects.reset(device.identifier)
        promptSessions[device.identifier]?.cancel(because: "Stopped because the phone was disconnected.")
        connectionErrors[device.identifier] = nil
        host(for: device.transport).disconnect(device.descriptor)
    }

    private func canAutoConnect(_ device: Device) -> Bool {
        device.transport == .usb || (attachedPhoneIDs[device.identifier] != nil && bluetoothHost.canAutoConnect(device.descriptor))
    }

    private func scheduleReconnect(for device: Device) {
        let identifier = device.identifier
        guard device.isLive,
              !manualDisconnects.contains(identifier),
              canAutoConnect(device) else { return }
        reconnects.schedule(identifier) { [weak self] in
            guard let self, device.isLive, device.identifier == identifier,
                  device.connectionState == .disconnected,
                  !self.manualDisconnects.contains(identifier), self.canAutoConnect(device) else { return }
            self.startConnection(device)
        }
    }

    func directConnectionID(for device: Device) -> UUID? {
        (bluetoothHost as? BluetoothHIDHost)?.connectionID(for: device.descriptor)
    }

    func directRoute(for device: Device) -> PhoneControlRoute? {
        let id = device.identifier
        guard device.isLive, device.isConnected, device.transport == .bluetoothHID,
              !pointerTests.contains(id), !autoLockRuns.contains(id), activeStages[id] == nil,
              promptSessions[id]?.isRunning != true, let screen = screenServices[id],
              let source = screen.selectedSourceID, screen.isRunning,
              let physical = screenPhoneIDs[id], verifiedScreens[id] == source, screenOwners[source] == id,
              let connection = (bluetoothHost as? BluetoothHIDHost)?.connectionID(for: device.descriptor)
        else { return nil }
        return PhoneControlRoute(deviceID: id, physicalID: physical, sourceID: source,
                                 stream: screen.streamID, connection: connection)
    }

    @discardableResult
    func drive(_ action: PhonePromptAction, on device: Device, route: PhoneControlRoute, displayed: PhoneScreenPreview? = nil) -> Bool {
        let id = route.deviceID
        guard directRoute(for: device) == route, controlTargetMatches(device),
              let screen = screenServices[id], let frame = displayed ?? screen.latestFrame,
              frame.sourceID == route.sourceID, (-0.1...1.5).contains(-frame.capturedAt.timeIntervalSinceNow),
              let host = bluetoothHost as? BluetoothHIDHost else {
            directInputStatus[id] = "Input unavailable"
            directInputErrors[id] = "Check the live screen and Bluetooth connection."
            return false
        }
        let descriptor = device.descriptor
        // Share the same per-phone exclusion used by diagnostics and agent startup.
        pointerTests.insert(id)
        directInputErrors[id] = nil
        directInputStatus[id] = PhonePaste.isPaste(action) ? "Pasting…" : "Sending input…"
        Task {
            defer { pointerTests.remove(id) }
            do {
                guard device.isLive, device.descriptor == descriptor, screen.streamID == route.stream,
                      host.connectionID(for: descriptor) == route.connection, controlTargetMatches(device),
                      let latest = screen.latestFrame, latest.sourceID == route.sourceID,
                      (-0.1...1.5).contains(-latest.capturedAt.timeIntervalSinceNow),
                      PhonePreviewGesture.targetMatches(frame.cgImage, latest.cgImage, action)
                else { throw PhoneVisionError.sourceChanged }
                try await host.dispatch(action, on: descriptor)
                let after = try await screen.preview(after: Date())
                guard after.sourceID == route.sourceID, screen.streamID == route.stream,
                      host.connectionID(for: descriptor) == route.connection else { throw PhoneVisionError.sourceChanged }
                directInputStatus[id] = "Input sent · preview updated"
            } catch {
                directInputStatus[id] = "Input unavailable"
                directInputErrors[id] = error.localizedDescription
            }
        }
        return true
    }

    func testControl(_ device: Device, menu: Bool = false) {
        guard device.isLive, device.isConnected, let host = bluetoothHost as? BluetoothHIDHost,
              device.transport == .bluetoothHID else { return }
        let descriptor = device.descriptor
        guard !pointerTests.contains(descriptor.identifier), !autoLockRuns.contains(descriptor.identifier),
              promptSessions[descriptor.identifier]?.isRunning != true else {
            controlTestStatus[descriptor.identifier] = "Wait for the current device request to finish."
            return
        }
        pointerTests.insert(descriptor.identifier)
        controlTestStatus[descriptor.identifier] = "Checking the selected phone…"
        Task {
            defer { pointerTests.remove(descriptor.identifier) }
            do {
                await phoneSetup.refresh()
                refreshPhoneNames()
                guard device.isLive, device.descriptor == descriptor else {
                    controlTestStatus[descriptor.identifier] = "The phone’s identity changed. Check its current name and select it again."
                    return
                }
                if menu {
                    guard let screen = screenServices[descriptor.identifier], screen.isRunning,
                          controlTargetMatches(device), device.isConnected else {
                        throw PhoneVisionError.sourceChanged
                    }
                    let stream = screen.streamID
                    let before = try await screen.capture(after: Date())
                    guard device.descriptor == descriptor, stream == screen.streamID, controlTargetMatches(device) else {
                        throw PhoneVisionError.sourceChanged
                    }
                    try await host.dispatch(PhoneNavigation.button2, on: descriptor)
                    let after = try await screen.capture(after: Date(), settlingFrom: before)
                    let snapshot = try await PhoneAppIntrospector.inspect(after)
                    guard device.descriptor == descriptor, stream == screen.streamID, controlTargetMatches(device) else {
                        throw PhoneVisionError.sourceChanged
                    }
                    controlTestStatus[descriptor.identifier] = PhoneNavigation.menuTestResult(snapshot)
                    return
                }
                controlTestStatus[descriptor.identifier] = "Moving the pointer on \(descriptor.name)…"
                try await host.testPointer(on: descriptor) { [weak self] in
                    guard let self, device.isLive, device.isConnected, device.descriptor == descriptor else { return false }
                    return self.controlTargetMatches(device)
                }
                controlTestStatus[descriptor.identifier] = "Sent to \(descriptor.name). Confirm the pointer moved only on that iPhone."
            } catch {
                controlTestStatus[descriptor.identifier] = "Pointer test failed: \(error.localizedDescription)"
                connectionErrors[descriptor.identifier] = error.localizedDescription
            }
        }
    }

    func disableAutoLock(_ device: Device) {
        guard device.isLive, device.transport == .bluetoothHID else { return }
        let descriptor = device.descriptor
        guard !autoLockRuns.contains(descriptor.identifier),
              promptSessions[descriptor.identifier]?.isRunning != true,
              !pointerTests.contains(descriptor.identifier) else {
            autoLockStatus[descriptor.identifier] = "Wait for the current device request to finish."
            return
        }
        guard device.isConnected else {
            autoLockStatus[descriptor.identifier] = "Connect \(device.name) over Bluetooth first."
            return
        }
        let screen = screenCapture(for: device)
        guard screen.isRunning, let source = screen.selectedSourceID,
              verifiedScreens[descriptor.identifier] == source, controlTargetMatches(device) else {
            autoLockStatus[descriptor.identifier] = "Connect \(device.name)’s USB screen before changing Auto-Lock."
            return
        }
        autoLockRuns.insert(descriptor.identifier)
        autoLockStatus[descriptor.identifier] = "Setting Auto-Lock to Never on \(device.name)…"
        let host = inputHost(for: device)
        let configurator = PhoneAutoLockConfigurator(
            openSearch: { try await host.pressKey(.search, on: descriptor) },
            type: { try await host.type($0, on: descriptor) },
            confirm: { try await host.pressKey(.enter, on: descriptor) },
            capture: { try await screen.capture(after: $0) },
            recognize: { frame in
                try await Task.detached(priority: .userInitiated) {
                    try PhoneVisionClient.makeScreenContext(frame).targets.map {
                        PhoneHomeTarget(text: $0.text, x: $0.x, y: $0.y)
                    }
                }.value
            },
            tap: { x, y in try await host.tap(.init(x: x, y: y), on: descriptor) },
            blockedReason: { [weak self, weak device] in
                guard let self, let device, device.isLive else { return "This device is no longer available." }
                if !device.isConnected || self.manualDisconnects.contains(descriptor.identifier) { return "The phone disconnected." }
                if screen.selectedSourceID != source { return "The phone’s screen source changed. Reconnect its USB screen and try again." }
                return nil
            }
        )
        Task {
            defer { autoLockRuns.remove(descriptor.identifier) }
            do {
                try await configurator.disableAutoLock(sourceID: source)
                autoLockStatus[descriptor.identifier] = "Auto-Lock is set to Never on \(device.name)."
            } catch {
                autoLockStatus[descriptor.identifier] = "Couldn’t disable Auto-Lock on \(device.name): \(error.localizedDescription)"
            }
        }
    }

    private func inspectSemanticScreen(frame: PhoneScreenFrame, focus: String? = nil,
                                       questions: [PhoneTransactionQuestion]) async throws -> PhoneScreenObservation {
        switch visionProvider {
        case .codex:
            return try await CodexPhonePlanner.inspectScreen(frame: frame, model: visionModel, question: focus, questions: questions)
        case .claude:
            return try await ClaudePhonePlanner.inspectScreen(frame: frame, model: visionModel, question: focus, questions: questions)
        case .uiTars, .onDevice:
            throw PhoneVisionError.unavailable("Choose Codex or Claude for LLM workflow decisions.")
        }
    }

    private func semanticAnswer(_ question: PhoneTransactionQuestion, frame: PhoneScreenFrame) async throws -> PhoneTransactionAnswer {
        let observation = try await inspectSemanticScreen(frame: frame, questions: [question])
        guard let answer = observation.semanticDecisions?.first?.answer(for: question, frameID: frame.id) else {
            throw PhoneVisionError.invalidDecision("The model did not answer the current screen question.")
        }
        return answer
    }

    private func semanticEvaluator(frame: PhoneScreenFrame, observation: PhoneScreenObservation) -> PhoneSemanticEvaluator {
        PhoneSemanticEvaluator(frame: frame, observation: observation, request: { [weak self] question, frame in
            guard let self else { throw PhoneTransactionError.unavailable }
            return try await self.semanticAnswer(question, frame: frame)
        })
    }

    func promptSession(for device: Device) -> DevicePromptSession {
        if let session = promptSessions[device.identifier] { return session }
        let descriptor = device.descriptor
        let host = inputHost(for: device)
        let screen = screenCapture(for: device)
        let blockedReason: () -> String? = { [weak self] in
            guard let self, device.isLive, device.identifier == descriptor.identifier
            else { return "This device is no longer available." }
            guard !self.manualDisconnects.contains(descriptor.identifier) else { return "Reconnect this iPhone before running a request." }
            if !self.runnerActive(for: descriptor) {
                guard device.transport == .bluetoothHID else { return self.phoneRunners.status(for: descriptor.identifier) }
                guard device.isConnected else { return "Connect this iPhone before running a request." }
            }
            guard !self.pointerTests.contains(descriptor.identifier) else { return "Wait for the pointer test to finish, then try again." }
            guard !self.autoLockRuns.contains(descriptor.identifier) else { return "Wait for Auto-Lock setup to finish." }
            return nil
        }
        let screenBlockedReason: () -> String? = { [weak self] in
            guard let self else { return "This device is no longer available." }
            guard screen.isRunning else { return "Connect this iPhone’s USB screen for requests that need to see the phone." }
            guard self.controlTargetMatches(device) else {
                return "Connect the USB screen belonging to this iPhone before running a request."
            }
            return nil
        }
        let visualBlockedReason: () -> String? = { [weak self] in
            guard let self else { return "This device is no longer available." }
            return self.visionUnavailabilityReason ?? screenBlockedReason()
        }
        let runnerClient = runnerProvider?(descriptor)
        // The optional runner remains available to workflows. Agent input always belongs
        // to the paired AssistiveTouch device, even when a runner also connects.
        let agentHost = bluetoothHost as? BluetoothHIDHost
        let thoughtLog = PhoneThoughtBuffer()
        let activeRunID = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        let planner = PhoneInteractionPlanner(
            allowHome: false,
            shouldStreamReasoning: { PhoneThoughtBuffer.isChainOfThoughtEnabled },
            onReasoningDelta: { delta in
                if let runID = activeRunID.withLock({ $0 }) {
                    thoughtLog.appendReasoningDelta(delta, for: runID)
                }
            },
            onReasoningEnd: {
                if let runID = activeRunID.withLock({ $0 }) {
                    thoughtLog.finishReasoningBlock(for: runID)
                }
            }
        )
        interactionPlanners[descriptor.identifier] = planner
        let control = PhoneVisualRunner.Control(route: { [weak self] in
            guard let self, device.isLive, device.identifier == descriptor.identifier,
                  device.transport == .bluetoothHID, device.isConnected, screen.isRunning,
                  let connection = agentHost?.connectionID(for: descriptor),
                  let source = screen.selectedSourceID, let phone = self.screenPhoneIDs[descriptor.identifier],
                  self.verifiedScreens[descriptor.identifier] == source,
                  self.screenOwners[source] == descriptor.identifier else { return nil }
            return PhoneControlRoute(deviceID: descriptor.identifier, physicalID: phone,
                sourceID: source, stream: screen.streamID, connection: connection)
        }, setActive: screen.setAgentActive, watch: screen.watch, unwatch: screen.unwatch,
           targetIsCurrent: screen.targetIsCurrent, permitsMotion: screen.permitsMotion,
           playerIsCurrent: screen.playerIsCurrent)
        let textReader = PhoneAppIntrospector.TextReader()
        var checking: DevicePromptCheckFactory?
        if let runnerClient {
            let verifier = DevicePromptVerifier(oracle: RunnerOracle(client: runnerClient),
                capture: { try await screen.capture(after: $0) },
                recognizeText: { try DevicePromptVerifier.recognizedText(in: $0) })
            checking = verifier.checkFactory
        }
        let perform: (PhonePromptAction) async throws -> Void = { [weak self] action in
            try await DevicePromptExecutor.perform(action, using: host, on: descriptor,
                checking: self?.visionProvider == .onDevice ? checking : nil)
        }
        let runner = PhoneVisualRunner(capture: { after in
            try await screen.capture(after: after)
        }, decide: { [weak self] goal, frame, history in
            guard let self else { throw PhoneVisionError.unavailable("This device is no longer available.") }
            try Task.checkCancellation()
            switch self.visionProvider {
            case .uiTars:
                return try await UITarsPhonePlanner.nextDecision(goal: goal, frame: frame, history: history)
            case .codex:
                return try await CodexPhonePlanner.locateInput(request: goal, frame: frame, model: self.visionModel)
            case .claude:
                return try await ClaudePhonePlanner.locateInput(request: goal, frame: frame, model: self.visionModel)
            case .onDevice:
                return try await PhoneVisionClient.nextDecision(goal: goal, frame: frame, history: history)
            }
        }, perform: perform, blockedReason: { blockedReason() ?? visualBlockedReason() },
            inspect: { [weak self] frame in
                guard let self else { throw PhoneVisionError.unavailable("This device is no longer available.") }
                switch self.visionProvider {
                case .codex: return try await CodexPhonePlanner.inspectScreen(frame: frame, model: self.visionModel)
                case .claude: return try await ClaudePhonePlanner.inspectScreen(frame: frame, model: self.visionModel)
                case .uiTars, .onDevice: return try await UITarsPhonePlanner.inspectScreen(frame: frame)
                }
            }, observe: { [weak self] frame, focus, questions in
                guard let self else { throw PhoneTransactionError.unavailable }
                return try await self.inspectSemanticScreen(frame: frame, focus: focus, questions: questions)
            }, semanticQuestions: { [weak self] script, stepID in
                if stepID == .account {
                    return [PhoneTransactionQuestion(AccountScreenPrompt.row(platform: script.network.rawValue,
                        ocrText: [], visualEvidence: "Identify the current account surface from the screenshot."))]
                }
                guard let step = self?.warmUpContracts()?.step(scriptIdentifier: script.identifier, stepID: stepID.rawValue) else { return [] }
                let row = WarmUpFailureClassifier.row(scriptIdentifier: script.identifier, platform: script.network.rawValue,
                    step: step, screenState: "See current screenshot", playbackSummary: nil, ocrText: [])
                var question = PhoneTransactionQuestion(row)
                question.options = WarmUpFailureClassifier.options(step: step).map { .init(id: $0.id, description: $0.description) }
                return question.options.count > 1 ? [question] : []
            }, prepareCleanupAction: { action, frame in
                try await HomeScreenRemovalGuard.prepare(action, frame: frame)
            }, classifyAccount: { [weak self] frame, observation, script, brief, accountPicker in
                guard let self else { throw PhoneTransactionError.unavailable }
                let scorer = self.semanticEvaluator(frame: frame, observation: observation)
                guard let handle = WarmUpStateTree.expectedHandle(brief), !handle.isEmpty,
                      let platform = Platform.allCases.first(where: { $0.displayName == script.network.rawValue }) else {
                    throw PhoneTransactionError.unavailable
                }
                return try await WarmUpAccountClassifier.classify(frame: frame,
                    platform: platform.displayName, accountLocation: WarmUpPlaybook.accountLocation(for: platform),
                    handle: handle, scorer: scorer, observation: observation, accountPicker: accountPicker)
            }, classifyFailure: { [weak self] frame, observation, script, stepID, playbackSummary in
                guard let self else { throw PhoneTransactionError.unavailable }
                let scorer = self.semanticEvaluator(frame: frame, observation: observation)
                guard let step = self.warmUpContracts()?.step(scriptIdentifier: script.identifier, stepID: stepID.rawValue) else {
                    throw PhoneTransactionError.unavailable
                }
                return try await WarmUpFailureClassifier.classify(frame: frame, observation: observation,
                    scriptIdentifier: script.identifier, platform: script.network.rawValue,
                    step: step, playbackSummary: playbackSummary, scorer: scorer)
            }, stepBudget: { [weak self] script, stepID in
                self?.warmUpContracts()?.step(scriptIdentifier: script.identifier, stepID: stepID.rawValue)?.budget
            }, compile: { [weak self] goal, script, progress in
                guard let self else { throw PhoneTransactionError.unavailable }
                let provider = self.visionProvider
                let model = self.visionModel
                let builtIn = try PhoneTransactionCompiler.builtIn(goal: goal, script: script)
                guard provider == .codex || provider == .claude else {
                    throw PhonePromptPlanningError.needsClarification("Choose Codex or Claude for LLM workflow decisions.")
                }
                try Task.checkCancellation()
                if let builtIn {
                    progress("Using the built-in app-opening workflow…")
                    return builtIn
                }
                let request: @MainActor @Sendable (String, String, String?) async throws -> PhoneTransactionPlan = { prompt, instructions, phase in
                    let data: Data
                    do {
                        switch provider {
                        case .codex:
                            data = try await CodexPhonePlanner.textResponse(prompt: prompt, instructions: instructions,
                                schema: PhoneTransactionCompiler.schema(for: phase), model: model)
                        case .claude:
                            data = try await ClaudePhonePlanner.textResponse(prompt: prompt, instructions: instructions,
                                schema: PhoneTransactionCompiler.schema(for: phase), model: model)
                        case .uiTars, .onDevice: throw PhoneTransactionError.unavailable
                        }
                    } catch PhonePlannerProcessError.timedOut {
                        throw PhoneVisionError.unavailable("Workflow preparation timed out before any phone input. Check the selected provider's connection and try again.")
                    }
                    return try JSONDecoder().decode(PhoneTransactionPlan.self, from: data)
                }
                if let script {
                    if script.activity == .watch,
                       let url = Bundle.main.url(forResource: PhoneTransactionCompiler.watchTemplateName(for: script.network), withExtension: "json") {
                        progress("Preparing \(script.network.rawValue) search and watch workflow…")
                        let instructions = "Extract a relevant search query from the persona's niche. Return one or two plain ASCII alphanumeric words, separated by one space, at most 32 characters. Return only the query JSON. Do not plan phone actions."
                        let data: Data
                        switch provider {
                        case .codex:
                            data = try await CodexPhonePlanner.textResponse(prompt: goal, instructions: instructions,
                                schema: PhoneTransactionCompiler.watchQuerySchema, model: model)
                        case .claude:
                            data = try await ClaudePhonePlanner.textResponse(prompt: goal, instructions: instructions,
                                schema: PhoneTransactionCompiler.watchQuerySchema, model: model)
                        case .uiTars, .onDevice: throw PhoneTransactionError.unavailable
                        }
                        struct Query: Decodable { let query: String }
                        let query = try JSONDecoder().decode(Query.self, from: data).query
                        return try PhoneTransactionCompiler.watch(script: script, query: query, template: Data(contentsOf: url))
                    }
                    guard let store = self.warmUpContracts() else { throw PhoneTransactionError.unavailable }
                    progress("Preparing warm-up: 0 of \(script.steps.count) steps ready…")
                    return try await PhoneTransactionCompiler.compilePhases(script: script, progress: progress) { step in
                        guard let contract = store.step(scriptIdentifier: script.identifier, stepID: step.id.rawValue) else {
                            throw PhoneTransactionError.unavailable
                        }
                        let configuration = String(decoding: try JSONEncoder().encode(script), as: UTF8.self)
                        let criteria = contract.successCriteria.joined(separator: "; ")
                        let failures = contract.failureModes.map { "\($0.id): \($0.detection); recovery: \($0.recovery); terminal: \($0.terminal)" }.joined(separator: "\n")
                        let prompt = """
                            Request: \(goal)
                            Warm-up configuration: \(configuration)
                            Compile ONLY phase \(step.id.rawValue): \(step.instruction)
                            Success criteria: \(criteria)
                            Failure contracts: \(failures)
                            """
                        let instructions = PhoneTransactionCompiler.instructions + """

                            This request compiles ONE phase of a larger fixed workflow. Return exactly one phase,
                            with id \(step.id.rawValue). Do not include other phases. Use at most 8 states and
                            concise conditions. The app assembles phases in registered order before any input.
                            Include branches for all valid entry surfaces (Home, another app, or the target app
                            when appropriate). Home can have an empty grid and unlabeled Dock icons. A Home
                            Screen is not a locked or unidentifiable app. Do not require icon text labels.
                            In advance the ONLY allowed command is swipe up; other branches observe/transition
                            or stop with null command. No waits or recovery taps in advance. In submit the only
                            command is a tap. In verifySubmission all commands are null. There is no back key;
                            locate and tap a visible back control when needed.
                            Open and consume have at most FOUR states. Reuse states instead of copying full
                            checks into each recovery. Keep conditions under 120 characters and targets under
                            140 characters. The runtime already handles verification retries and action budgets.
                            """
                        return try await request(prompt, instructions, step.id.rawValue)
                    }
                }
                progress("Asking \(provider.displayName) to prepare the workflow…")
                let prompt = try PhoneTransactionCompiler.request(goal: goal, script: nil)
                return try await request(prompt, PhoneTransactionCompiler.instructions, nil)
            }, classify: { [weak self] question, frame in
                guard let self else { throw PhoneTransactionError.unavailable }
                return try await self.semanticAnswer(question, frame: frame)
            }, recordDecision: { record, jpeg in
                guard let journal = SemanticIfCaptureJournal.configured() else { return }
                Task.detached(priority: .utility) { journal.write(record, jpeg: jpeg) }
            }, control: control, interactiveInput: .init(perform: { [weak self] action in
                guard let self, let agentHost, self.controlTargetMatches(device) else { throw PhoneVisionError.sourceChanged }
                try await agentHost.dispatch(action, on: descriptor)
            }, captureAfterInput: { after, before in
                try await screen.capture(after: after, settlingFrom: before)
            }), prepareInteraction: { [weak self] frame, history in
                guard let self else { throw PhoneTransactionError.unavailable }
                try planner.prepare(frame: frame, history: history, provider: self.visionProvider, model: self.visionModel)
            }, finishInteraction: { planner.resetForNewRun() }, endInteraction: { planner.close() },
               fastDirectLoop: true, introspect: { frame in
                try await PhoneAppIntrospector.inspect(frame, reader: textReader)
            }, interact: { [weak self] goal, snapshot, history in
                guard let self else { throw PhoneVisionError.unavailable("This device is no longer available.") }
                return try await planner.decide(goal: goal, snapshot: snapshot, history: history,
                    provider: self.visionProvider, model: self.visionModel)
            })
        let session = DevicePromptSession(deviceName: descriptor.name, deviceIdentifier: descriptor.identifier,
            thoughtLog: thoughtLog, activeRunID: activeRunID, blockedReason: blockedReason,
            visualRunner: runner, visualBlockedReason: visualBlockedReason,
            agentBlockedReason: { [weak self] in
                guard device.transport == .bluetoothHID, device.isConnected, agentHost?.connectionID(for: descriptor) != nil else {
                    return "Connect the paired Bluetooth device in AssistiveTouch before running the Agent."
                }
                return switch self?.visionProvider {
                case .codex, .claude: nil
                default: "Choose Codex or Claude for app inspection."
                }
            },
            onVisualStart: { [weak self] in
                guard let self, self.visionProvider == .onDevice else { return }
                PhoneVisionClient.prewarm()
            },
            onRetire: { [weak self] in
                planner.close()
                self?.interactionPlanners.removeValue(forKey: descriptor.identifier)
            })
        promptSessions[descriptor.identifier] = session
        return session
    }

    func screenCapture(for device: Device) -> PhoneScreenCaptureService {
        if let service = screenServices[device.identifier] { return service }
        let service = PhoneScreenCaptureService()
        let id = device.identifier
        service.onInterruption = { [weak self] source in
            guard let self, self.verifiedScreens[id] == source, self.screenOwners[source] == id,
                  let phone = self.screenPhoneIDs[id] else { return }
            self.promptSessions[id]?.cancel(because: "The USB preview was interrupted. Start a new request once it’s live.")
            self.restorePreview(id, source: source, phone: phone)
        }
        screenServices[device.identifier] = service
        return service
    }

    /// Capture can fail with no USB inventory change. Restore only the preview.
    /// A manual stop, replacement stream or changed owner supersedes this retry.
    private func restorePreview(_ id: String, source: String, phone: String) {
        guard let screen = screenServices[id], !disabledScreenAutoConnections.contains(id) else { return }
        let generation = screen.streamID
        screenReconnects.schedule(id) { [weak self, weak screen] in
            guard let self, let screen, self.screenServices[id] === screen,
                  screen.streamID == generation, !screen.isRunning, !screen.isStarting,
                  !self.disabledScreenAutoConnections.contains(id) else { return }
            await self.phoneSetup.refresh()
            let inventory = try? await PhoneScreenCaptureService.discoverSources()
            guard self.screenServices[id] === screen, screen.streamID == generation,
                  !screen.isRunning, !screen.isStarting, screen.selectedSourceID == source,
                  !self.disabledScreenAutoConnections.contains(id),
                  self.screenConnectionAttempts[id] == nil, self.screenConnectionStops[id] == nil,
                  let device = self.allDevices().first(where: { $0.isLive && $0.identifier == id }) else { return }
            if let inventory, self.promptSessions[id]?.isRunning != true, screen.authorizationStatus == .authorized,
               PhoneScreenAssociation.canRestore(source, physicalID: phone, for: id,
                   phones: self.screenPhoneIdentities, sources: inventory) {
                await screen.updateSources(inventory)
                do {
                    try await self.connectScreen(for: device, sourceID: source, automatically: true)
                    return
                } catch is CancellationError { return }
                catch { /* connectScreen records the failure. Retry only the same preview. */ }
            }
            self.restorePreview(id, source: source, phone: phone)
        }
    }

    private var screenPhoneIdentities: [PhoneScreenPhoneIdentity] {
        phoneSetup.phones.map { PhoneScreenPhoneIdentity(id: $0.id, name: $0.name,
            bluetoothAddress: $0.bluetoothAddress, trusted: $0.trusted) }
    }

    private func refreshPhoneNames() {
        let phones = screenPhoneIdentities
        guard !phones.isEmpty else { return }
        for device in allDevices() where device.isLive {
            guard let current = PhoneScreenAssociation.trustedName(for: device.identifier, phones: phones),
                  current != device.name else { continue }
            device.name = current
            controlTestStatus[device.identifier] = nil
        }
    }

    private func controlTargetMatches(_ device: Device) -> Bool {
        let id = device.identifier
        let phones = screenPhoneIdentities
        let phoneID = screenPhoneIDs[id]
        guard PhoneScreenAssociation.matchesControlTarget(identifier: id, name: device.name,
                  screenPhoneID: phoneID, phones: phones) else { return false }
        guard let screen = screenServices[id], screen.isRunning || screen.isStarting else {
            return verifiedScreens[id] == nil && phoneID == nil
        }
        guard screen.isRunning, phoneID != nil, let source = screen.selectedSourceID,
              verifiedScreens[id] == source, screenOwners[source] == id else { return false }
        return PhoneScreenAssociation.allowsSelection(source, for: id, phones: phones,
            sources: screen.sources, automatic: automaticScreens.contains(id))
    }

    func matchingScreenSource(for device: Device) -> String? {
        guard device.isLive else { return nil }
        return PhoneScreenAssociation.matchingSource(bluetoothAddress: device.identifier,
            phones: screenPhoneIdentities, sources: screenCapture(for: device).sources)
    }

    func isScreenAutoConnectDisabled(for device: Device) -> Bool {
        disabledScreenAutoConnections.contains(device.identifier)
    }

    func refreshDeviceScreens() async {
        if let screenRefreshTask {
            screenRefreshRequested = true
            await screenRefreshTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                self.screenRefreshRequested = false
                await self.refreshDeviceScreensPass()
            } while self.screenRefreshRequested
            self.screenRefreshTask = nil
        }
        screenRefreshTask = task
        await task.value
    }

    private func refreshDeviceScreensPass() async {
        let devices = allDevices().filter(\.isLive)
        guard !devices.isEmpty else { return }
        // Share discovery, never a capture session or first-frame barrier.
        await phoneSetup.refresh()
        refreshPhoneNames()
        // Camera permission belongs to the Mac app. Ask once, before discovery,
        // when a trusted, bound iPhone needs its first automatic preview.
        let phones = screenPhoneIdentities
        if let device = devices.first(where: {
            !isScreenAutoConnectDisabled(for: $0) &&
            PhoneScreenAssociation.selectedPhone(bluetoothAddress: $0.identifier, phones: phones) != nil
        }) {
            let screen = screenCapture(for: device)
            if screen.authorizationStatus == .notDetermined {
                _ = await screen.requestCameraAuthorization()
                guard !Task.isCancelled else { return }
                await phoneSetup.refresh()
            }
        }
        let inventory: [PhoneScreenSource]
        do {
            inventory = try await PhoneScreenCaptureService.discoverSources()
        } catch {
            for device in devices where device.isLive {
                screenConnectionErrors[device.identifier] = error.localizedDescription
            }
            return
        }
        await withDiscardingTaskGroup { group in
            for device in devices where device.isLive {
                let id = device.persistentModelID
                group.addTask { await self.refreshScreen(id, inventory: inventory) }
            }
        }
    }

    private func refreshScreen(_ id: PersistentIdentifier, inventory: [PhoneScreenSource]) async {
        guard let device = context.model(for: id) as? Device, device.isLive else { return }
        let identifier = device.identifier
        let screen = screenCapture(for: device)
        await screen.updateSources(inventory)
        guard device.isLive, device.identifier == identifier,
              !screen.isStarting, screenConnectionAttempts[identifier] == nil,
              screenConnectionStops[identifier] == nil else { return }
        if let source = verifiedScreens[identifier] {
            let phones = screenPhoneIdentities
            if screen.isRunning, screen.selectedSourceID == source,
               let phone = PhoneScreenAssociation.selectedPhone(bluetoothAddress: identifier, phones: phones),
               screenPhoneIDs[identifier] == phone.id,
               PhoneScreenAssociation.allowsSelection(source, for: identifier, phones: phones,
                   sources: inventory, automatic: automaticScreens.contains(identifier)) {
                screenConnectionErrors[identifier] = nil
                return
            }
            await stopScreen(for: device, manual: false)
            guard device.isLive, device.identifier == identifier else { return }
        }
        guard screen.authorizationStatus == .authorized, !screen.isRunning,
              !isScreenAutoConnectDisabled(for: device), promptSessions[identifier]?.isRunning != true,
              let sourceID = matchingScreenSource(for: device) else { return }
        do {
            try await connectScreen(for: device, sourceID: sourceID, automatically: true)
        } catch is CancellationError {
        } catch {
            guard device.isLive, device.identifier == identifier, !isScreenAutoConnectDisabled(for: device) else { return }
            screenConnectionErrors[identifier] = error.localizedDescription
        }
    }

    func connectScreen(for device: Device, sourceID: String, automatically: Bool = false) async throws {
        guard device.isLive else { throw PhoneVisionError.unavailable("This device is no longer available.") }
        let identifier = device.identifier
        if automatically, disabledScreenAutoConnections.contains(identifier) { return }
        let service = screenCapture(for: device)
        guard screenConnectionAttempts[identifier] == nil,
              screenConnectionStops[identifier] == nil, !service.isStarting else {
            let error = PhoneVisionError.unavailable("Wait for the current screen connection to finish.")
            screenConnectionErrors[identifier] = error.localizedDescription
            throw error
        }
        if !automatically {
            screenReconnects.reset(identifier)
            disabledScreenAutoConnections.remove(identifier)
            screenConnectionErrors[identifier] = nil
        }
        guard promptSessions[identifier]?.isRunning != true else {
            let error = PhoneVisionError.unavailable("Stop the current request before changing its screen.")
            screenConnectionErrors[identifier] = error.localizedDescription
            throw error
        }
        let attempt = UUID()
        screenConnectionAttempts[identifier] = attempt
        defer {
            if screenConnectionAttempts[identifier] == attempt {
                screenConnectionAttempts[identifier] = nil
            }
        }
        var startedCapture = false
        do {
            if !automatically { await phoneSetup.refresh() }
            try Task.checkCancellation()
            guard device.isLive, device.identifier == identifier,
                  screenConnectionAttempts[identifier] == attempt,
                  !disabledScreenAutoConnections.contains(identifier) else { throw CancellationError() }
            let phones = screenPhoneIdentities
            guard let phone = PhoneScreenAssociation.selectedPhone(bluetoothAddress: identifier, phones: phones),
                  service.sources.contains(where: { $0.id == sourceID }) else {
                throw PhoneVisionError.unavailable("Couldn’t identify the trusted USB phone for \(device.name). Unlock it, confirm Trust, and refresh.")
            }
            guard PhoneScreenAssociation.allowsSelection(sourceID, for: identifier, phones: phones,
                      sources: service.sources, automatic: automatically) else {
                throw PhoneVisionError.unavailable("Choose the USB screen belonging to \(device.name).")
            }
            if screenPhoneIDs.contains(where: { $0.key != identifier && $0.value == phone.id }) {
                throw PhoneVisionError.unavailable("This iPhone already has a device session.")
            }
            if let owner = screenOwners[sourceID], owner != identifier {
                throw PhoneVisionError.unavailable("This screen is already connected to another device session.")
            }
            screenPhoneIDs[identifier] = phone.id
            screenOwners[sourceID] = identifier
            startedCapture = true
            try await service.start(sourceID: sourceID)
            try Task.checkCancellation()
            guard device.isLive, device.identifier == identifier,
                  screenConnectionAttempts[identifier] == attempt,
                  !disabledScreenAutoConnections.contains(identifier) else { throw CancellationError() }
            let currentPhones = screenPhoneIdentities
            guard PhoneScreenAssociation.selectedPhone(bluetoothAddress: identifier, phones: currentPhones)?.id == phone.id,
                  PhoneScreenAssociation.allowsSelection(sourceID, for: identifier, phones: currentPhones,
                      sources: service.sources, automatic: automatically) else { throw PhoneScreenCaptureError.sourceChanged }
            if automatically { automaticScreens.insert(identifier) } else { automaticScreens.remove(identifier) }
            screenOwners = screenOwners.filter { $0.value != identifier || $0.key == sourceID }
            verifiedScreens[identifier] = sourceID
            screenReconnects.reset(identifier)
            screenConnectionErrors[identifier] = nil
        } catch {
            guard screenConnectionAttempts[identifier] == attempt else { throw CancellationError() }
            if !(error is CancellationError) {
                screenConnectionErrors[identifier] = error.localizedDescription
            }
            if startedCapture {
                verifiedScreens[identifier] = nil
                await service.stop()
                if screenConnectionAttempts[identifier] == attempt {
                    releaseScreen(for: identifier)
                }
            }
            throw error
        }
    }

    func stopScreen(for device: Device, manual: Bool = true) async {
        guard device.isLive else { return }
        let identifier = device.identifier
        if manual { disabledScreenAutoConnections.insert(identifier) }
        screenReconnects.reset(identifier)
        screenConnectionAttempts[identifier] = nil
        let stop = UUID()
        screenConnectionStops[identifier] = stop
        promptSessions[identifier]?.cancel(because: "Stopped because screen capture was disconnected.")
        verifiedScreens[identifier] = nil
        await screenServices[identifier]?.stop()
        if screenConnectionStops[identifier] == stop {
            releaseScreen(for: identifier)
            screenConnectionStops[identifier] = nil
        }
    }

    private func releaseScreen(for identifier: String) {
        screenOwners = screenOwners.filter { $0.value != identifier }
        automaticScreens.remove(identifier)
        screenPhoneIDs[identifier] = nil
    }

    func bind(_ device: Device, to persona: Persona) {
        persona.device = device
        persona.deviceName = device.name
        try? context.save()
    }

    func unbind(_ persona: Persona) {
        persona.device = nil
        persona.deviceName = ""
        try? context.save()
    }

    func remove(_ device: Device) {
        manualDisconnects.remove(device.identifier)
        reconnects.reset(device.identifier)
        screenReconnects.reset(device.identifier)
        autoLockRuns.remove(device.identifier)
        disabledScreenAutoConnections.remove(device.identifier)
        screenConnectionAttempts[device.identifier] = nil
        screenConnectionStops[device.identifier] = nil
        screenConnectionErrors[device.identifier] = nil
        promptSessions.removeValue(forKey: device.identifier)?.retire(because: "Stopped because the device was removed.")
        if let screen = screenServices.removeValue(forKey: device.identifier) {
            Task { await screen.stop() }
        }
        verifiedScreens[device.identifier] = nil
        releaseScreen(for: device.identifier)
        controlTestStatus[device.identifier] = nil
        autoLockStatus[device.identifier] = nil
        host(for: device.transport).disconnect(device.descriptor)
        context.delete(device)
        try? context.save()
    }

    private func handle(_ event: DeviceHostEvent) {
        switch event {
        case .discovered(let descriptor):
            if allDevices().contains(where: { $0.identifier == descriptor.identifier }) { return }
            let device = Device(name: descriptor.name, modelName: "Bluetooth device",
                transport: descriptor.transport, identifier: descriptor.identifier)
            context.insert(device)
            try? context.save()
        case .connectionChanged(let identifier, let state):
            guard let device = allDevices().first(where: { $0.identifier == identifier }) else { return }
            if state == .connected, device.transport == .bluetoothHID,
               attachedPhoneIDs[identifier] == nil,
               PhoneScreenAssociation.selectedPhone(bluetoothAddress: identifier, phones: screenPhoneIdentities) == nil {
                bluetoothHost.disconnect(device.descriptor)
                return
            }
            device.connectionState = state
            if state == .disconnected {
                if device.transport == .bluetoothHID || !runnerActive(for: device.descriptor) {
                    let reason = device.transport == .bluetoothHID
                        ? "Bluetooth input disconnected. The USB preview can stay live. Start a new request when Bluetooth reconnects."
                        : "Stopped because the phone disconnected."
                    promptSessions[identifier]?.cancel(because: reason)
                }
                scheduleReconnect(for: device)
            }
            if state == .connected {
                reconnects.reset(identifier)
                manualDisconnects.remove(identifier)
                connectionErrors[identifier] = nil
                device.lastSeen = .now
            }
            try? context.save()
        case .addressLearned(let identifier, let address):
            guard let device = allDevices().first(where: { $0.identifier == identifier }) else { return }
            device.identifier = address
            try? context.save()
        }
    }

    private func allDevices() -> [Device] {
        (try? context.fetch(FetchDescriptor<Device>())) ?? []
    }

    /// Opt-in local automation: queues a warm-up posted as a distributed notification whose object is a WarmUpAutomationRequest JSON string.
    private func observeAutomation() {
        guard UserDefaults.standard.bool(forKey: WarmUpAutomationRequest.enabledKey) else { return }
        _ = DistributedNotificationCenter.default().addObserver(forName: WarmUpAutomationRequest.notification,
            object: nil, queue: .main) { [weak self] note in
            guard let json = note.object as? String else { return }
            MainActor.assumeIsolated { self?.runAutomation(json) }
        }
    }

    private func runAutomation(_ json: String) {
        guard let request = try? JSONDecoder().decode(WarmUpAutomationRequest.self, from: Data(json.utf8)),
              let platform = WarmUpPlaybook.platforms.first(where: { $0.displayName == request.platform }) else {
            NSLog("ShortReel automation: invalid warm-up request")
            return
        }
        var configuration = WarmUpConfiguration()
        configuration.platform = platform
        configuration.profileName = request.name
        configuration.profileHandle = request.handle
        configuration.profileNarrative = request.narrative
        configuration.niche = request.niche
        configuration.phaseIndex = request.phaseIndex
        configuration.sessionMinutes = request.minutes
        configuration.itemsToView = request.items
        // The day's phase caps engagement, as in the Stage daily session; only TikTok Watch automates it.
        configuration.likeLimit = platform == .tikTok ? min(max(request.likes, 0), configuration.phase.maxLikes) : 0
        configuration.followLimit = platform == .tikTok ? min(max(request.follows, 0), configuration.phase.maxFollows) : 0
        guard configuration.validationMessage == nil, let script = configuration.script else {
            NSLog("ShortReel automation: %@", configuration.validationMessage ?? "no script")
            return
        }
        start()
        Task { [weak self] in
            for _ in 0..<90 {
                guard let self else { return }
                if let device = self.allDevices().first(where: { $0.name == request.device && $0.isLive }) {
                    let session = self.promptSession(for: device)
                    guard !session.isRunning, session.queuedCount == 0 else {
                        NSLog("ShortReel automation: %@ already has a warm-up queued or running", request.device)
                        return
                    }
                    // Only watch navigation, which never submits content, may be acknowledged by the automation that inspected its
                    // captures; an unverified like or follow stays for a person.
                    if request.acknowledgeWatchReviews {
                        for entry in session.entries where entry.status == .needsReview && entry.reviewedAt == nil
                            && entry.warmUpScript?.activity == .watch && !["like", "follow"].contains(entry.transactionCheckpoint?.phase ?? "") {
                            session.acknowledgeReview(id: entry.id)
                        }
                    }
                    if session.unavailableReason == nil, session.screenUnavailableReason == nil {
                        self.prepareVisionProvider()
                        session.submit(workflow: .warmUp, details: configuration.scriptBrief, warmUpScript: script)
                        NSLog("ShortReel automation: queued %@ on %@", script.title, request.device)
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
            NSLog("ShortReel automation: %@ was not ready", request.device)
        }
    }
}

struct WarmUpAutomationRequest: Decodable, Sendable {
    static let enabledKey = "warmUpAutomationEnabled"
    static let notification = Notification.Name("com.joeblau.shortreel.automation.warmUp")
    let device: String
    let name: String
    let handle: String
    let narrative: String
    let niche: String
    let platform: String
    let phaseIndex: Int
    let minutes: Int
    let items: Int
    let likes: Int
    let follows: Int
    var acknowledgeWatchReviews = false

    enum CodingKeys: String, CodingKey {
        case device, name, handle, narrative, niche, platform, phaseIndex, minutes, items, likes, follows, acknowledgeWatchReviews
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        device = try values.decode(String.self, forKey: .device)
        name = try values.decode(String.self, forKey: .name)
        handle = try values.decode(String.self, forKey: .handle)
        narrative = try values.decode(String.self, forKey: .narrative)
        niche = try values.decode(String.self, forKey: .niche)
        platform = try values.decode(String.self, forKey: .platform)
        phaseIndex = try values.decode(Int.self, forKey: .phaseIndex)
        minutes = try values.decode(Int.self, forKey: .minutes)
        items = try values.decode(Int.self, forKey: .items)
        likes = try values.decode(Int.self, forKey: .likes)
        follows = try values.decode(Int.self, forKey: .follows)
        acknowledgeWatchReviews = try values.decodeIfPresent(Bool.self, forKey: .acknowledgeWatchReviews) ?? false
    }
}

enum DeviceActivity: Equatable, Sendable {
    case agent
    case stage(String)
    case autoLock

    var title: String {
        switch self {
        case .agent: "Agent Running"
        case .stage(let name): "Running \(name)"
        case .autoLock: "Setting Auto-Lock"
        }
    }
}
