import AVFoundation
import SwiftData
import SwiftUI

struct DeviceGalleryView: View {
    var onAddDevice: () -> Void

    @Query(sort: \Device.createdAt) private var devices: [Device]
    @Environment(DeviceManager.self) private var deviceManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var promptDevice: Device?
    @State private var isInspectorPresented = false
    @State private var inspectorSegment: DeviceInspectorSegment = .agent
    @State private var refreshRevision = 0
    @State private var refreshing = false
    @State private var group = PhoneGroupDraft()
    private var selectingPhones: Bool { isInspectorPresented && inspectorSegment == .agent && group.isOpen }

    private var liveDevices: [Device] { devices.filter(\.isLive) }
    private let cardWidth: CGFloat = 260
    private let columnSpacing: CGFloat = 24
    private let galleryPadding: CGFloat = 24

    private struct RefreshID: Equatable {
        let devices: [PersistentIdentifier]
        let revision: Int
    }

    var body: some View {
        Group {
            if liveDevices.isEmpty {
                ContentUnavailableView {
                    Label("No Phones", systemImage: "iphone")
                } description: {
                    Text("Connect an iPhone to see its screen and give it instructions.")
                } actions: {
                    Button("Connect iPhone", action: onAddDevice)
                }
            } else {
                GeometryReader { geometry in
                    let columns = galleryColumns(for: geometry.size.width)

                    ScrollView {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
                            ForEach(liveDevices, id: \.persistentModelID) { device in
                                if device.isLive {
                                    DeviceScreenCard(
                                        device: device,
                                        width: cardWidth,
                                        isSelected: selectingPhones ? group.selection.contains(device.identifier)
                                            : isInspectorPresented && promptDevice == device,
                                        selectingPhones: selectingPhones,
                                        onToggle: {
                                            guard (deviceManager.groupProgress?.running ?? 0) == 0 else { return }
                                            group.toggle(device)
                                        },
                                        onPrompt: {
                                            if !selectingPhones, isInspectorPresented, promptDevice == device, inspectorSegment == .agent {
                                                isInspectorPresented = false
                                            } else {
                                                group.isOpen = false
                                                promptDevice = device
                                                inspectorSegment = .agent
                                                isInspectorPresented = true
                                            }
                                        },
                                        onSettings: {
                                            promptDevice = device
                                            inspectorSegment = .settings
                                            isInspectorPresented = true
                                        }
                                    )
                                }
                            }
                        }
                        .padding(galleryPadding)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: columns.count)
                    }
                }
            }
        }
        .onChange(of: liveDevices.map(\.identifier)) { _, identifiers in
            group.selection.formIntersection(identifiers)
            group.choices = group.choices.filter { identifiers.contains($0.key) }
            if identifiers.isEmpty { group = PhoneGroupDraft() }
            if promptDevice?.isLive == false {
                promptDevice = nil
                isInspectorPresented = false
            }
        }
        .navigationTitle("ShortReel")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if selectingPhones {
                        group.isOpen = false
                    } else {
                        if promptDevice?.isLive != true { promptDevice = liveDevices.first }
                        inspectorSegment = .agent
                        isInspectorPresented = true
                        group.isOpen = true
                    }
                } label: {
                    Label(selectingPhones ? "Done" : "Select Phones", systemImage: "checkmark.circle")
                        .labelStyle(.titleAndIcon)
                }
                .help("Give several iPhones the same request")
                .disabled(liveDevices.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    refreshRevision += 1
                } label: {
                    Label("Refresh Screens", systemImage: "arrow.clockwise")
                }
                .disabled(refreshing)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: onAddDevice) {
                    Label("Connect iPhone", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    toggleInspector()
                } label: {
                    Label(isInspectorPresented ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing")
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help(isInspectorPresented ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
            }
        }
        .task(id: RefreshID(devices: liveDevices.map(\.persistentModelID), revision: refreshRevision)) {
            refreshing = true
            await deviceManager.refreshDeviceScreens()
            if !Task.isCancelled { refreshing = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshRevision += 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshRevision += 1 }
        }
        .inspector(isPresented: $isInspectorPresented) {
            DevicePromptInspector(device: promptDevice, devices: liveDevices, segment: $inspectorSegment, group: $group)
        }
        .onChange(of: inspectorSegment) { previous, _ in
            if previous == .settings { refreshRevision += 1 }
        }
        .onChange(of: isInspectorPresented) { _, presented in
            if !presented, inspectorSegment == .settings { refreshRevision += 1 }
        }
    }

    private func galleryColumns(for width: CGFloat) -> [GridItem] {
        let availableWidth = max(0, width - galleryPadding * 2)
        let count = max(1, Int((availableWidth + columnSpacing) / (cardWidth + columnSpacing)))
        return Array(
            repeating: GridItem(.fixed(cardWidth), spacing: columnSpacing, alignment: .top),
            count: min(count, max(1, liveDevices.count))
        )
    }

    private func toggleInspector() {
        if isInspectorPresented {
            isInspectorPresented = false
            return
        }
        if promptDevice == nil || promptDevice?.isLive == false { promptDevice = liveDevices.first }
        isInspectorPresented = true
    }
}

private struct PhoneGroupDraft {
    var isOpen = false
    var selection: Set<String> = []
    var choices: [String: PhonePersonaChoice] = [:]
    var prompt = ""

    mutating func toggle(_ device: Device) {
        if !selection.insert(device.identifier).inserted { selection.remove(device.identifier) }
    }
}

private struct PhoneGroupComposer: View {
    let devices: [Device]
    @Binding var group: PhoneGroupDraft
    @Environment(DeviceManager.self) private var manager
    @Query(sort: \Persona.displayName) private var personas: [Persona]
    @State private var addingFor: String?
    @FocusState private var focused: Bool

    private var selected: [Device] { devices.filter { group.selection.contains($0.identifier) } }
    private var ready: [Device] { selected.filter { manager.promptSession(for: $0).groupUnavailableReason == nil } }
    private var running: Bool { (manager.groupProgress?.running ?? 0) > 0 }
    private var goal: String { group.prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: Bool { goal.count > DevicePromptPlanner.maximumPromptLength }

    private func resolution(_ device: Device) -> PhonePersonaChoice.Resolution {
        group.choices[device.identifier, default: .assigned].resolve(for: device, among: personas)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text("Running objective").font(.headline)
                } else {
                    Button("Select Ready") {
                        group.selection = Set(devices.filter { manager.promptSession(for: $0).groupUnavailableReason == nil }.map(\.identifier))
                    }
                    Button("Clear") { group.selection.removeAll() }
                        .disabled(group.selection.isEmpty)
                }
                Spacer()
                Button("Done") { group.isOpen = false }
            }
            .glassAction()
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(running ? selected : devices, id: \.persistentModelID) { device in
                        phoneRow(device)
                    }
                    if !running && !selected.isEmpty {
                        Menu {
                            personaOptions(for: selected)
                        } label: {
                            Label("Set personas for selection", systemImage: "person.2")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .font(.callout)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            if let run = manager.groupRun, let progress = manager.groupProgress {
                HStack {
                    Text(summary(progress, skipped: run.skipped.count))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    if running {
                        Button("Stop Group", systemImage: "stop.fill", role: .destructive) { manager.stopGroup() }
                            .glassAction()
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 16)
            }
            if !running { objective }
        }
        .padding(.bottom, 16)
        .onAppear {
            if running, let run = manager.groupRun {
                group.selection = Set(run.requests.keys).union(run.skipped.keys)
                    .intersection(devices.map(\.identifier))
            }
        }
        .sheet(isPresented: Binding(get: { addingFor != nil }, set: { if !$0 { addingFor = nil } })) {
            AddPersonaView { persona in
                if let id = addingFor { group.choices[id] = .specific(persona.persistentModelID) }
            }
        }
    }

    private func phoneRow(_ device: Device) -> some View {
        let id = device.identifier
        let session = manager.promptSession(for: device)
        let selected = group.selection.contains(id)
        let choice = resolution(device)
        let reason = session.groupUnavailableReason
        let entry = manager.groupRun?.requests[id].flatMap { request in session.entries.last { $0.id == request } }
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                group.toggle(device)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(selected ? Color.accentColor : .secondary)
                    Text(device.name).font(.headline).lineLimit(1)
                    Spacer()
                    if running, let entry {
                        InspectorStatus(title: entry.status.displayName, color: entry.status.isActive ? .accentColor : .secondary)
                    } else {
                        InspectorStatus(title: reason == nil ? "Ready" : "Unavailable", color: reason == nil ? .green : .orange)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(running)
            .accessibilityValue(selected ? "Selected" : "Not selected")
            if running, let entry {
                if let persona = entry.persona { Label(persona.category, systemImage: "person.crop.circle") }
                Text(entry.message).foregroundStyle(.secondary).lineLimit(3)
            } else if running, let skipped = manager.groupRun?.skipped[id] {
                Text(skipped).foregroundStyle(.secondary)
            } else {
                if let reason { Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if selected {
                    Menu {
                        personaOptions(for: [device])
                        Divider()
                        Button("Add Persona…", systemImage: "person.badge.plus") { addingFor = id }
                    } label: {
                        Label(choice.profile?.category ?? (choice == .withoutPersona ? "No persona" : "Choose persona"),
                              systemImage: "person.crop.circle")
                            .lineLimit(1)
                    }
                    .menuStyle(.button)
                    .glassAction()
                    .disabled(running)
                    .accessibilityLabel("Persona for \(device.name)")
                }
            }
        }
        .font(.callout)
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(selected ? Color.accentColor.opacity(0.45) : .primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func personaOptions(for phones: [Device]) -> some View {
        Button("Use assigned personas") { apply(.assigned, to: phones) }
        Button("No persona") { apply(.withoutPersona, to: phones) }
        Divider()
        ForEach(personas.filter { $0.isLive && $0.taskProfile != nil }, id: \.persistentModelID) { persona in
            Button(persona.label) { apply(.specific(persona.persistentModelID), to: phones) }
        }
    }

    private func apply(_ choice: PhonePersonaChoice, to phones: [Device]) {
        for device in phones { group.choices[device.identifier] = choice }
    }

    private var objective: some View {
        let targets = ready
        let missing = targets.filter { resolution($0) == .needsChoice }
        let canSend = !targets.isEmpty && missing.isEmpty && !tooLong && !goal.isEmpty
        return VStack(alignment: .leading, spacing: 9) {
            if tooLong {
                Text("Use up to \(DevicePromptPlanner.maximumPromptLength) characters.").foregroundStyle(.orange)
            } else if !missing.isEmpty {
                Text("Choose a persona or select No persona for \(missing.map(\.name).joined(separator: ", ")).")
                    .foregroundStyle(.secondary)
            } else if selected.count != targets.count {
                Text("Will skip \(selected.count - targets.count) unavailable phones.").foregroundStyle(.secondary)
            } else if targets.isEmpty {
                Text("Select phones above or click their screens.").foregroundStyle(.secondary)
            } else if goal.isEmpty && targets.allSatisfy({ resolution($0).profile != nil }) {
                Button("Use each persona’s interests", systemImage: "sparkles") {
                    group.prompt = "Choose one item in the current app based on your persona’s interests. Open it and explain your choice."
                    focused = true
                }
                .buttonStyle(.borderless)
                .help("Draft a persona-led objective for review")
            }
            VStack(alignment: .leading, spacing: 12) {
                TextField("Give these phones an objective…", text: $group.prompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(2...5)
                    .focused($focused)
                    .onSubmit { if canSend { send() } }
                    .accessibilityLabel("Group objective")
                HStack {
                    Text("\(targets.count) ready").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(targets.isEmpty ? "Run" : targets.count == 1 ? "Run on 1 Phone" : "Run on \(targets.count) Phones",
                           systemImage: "arrow.up", action: send)
                        .glassAction(primary: true)
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(14)
            .modifier(GlassField(radius: 20))
        }
        .font(.callout)
        .padding(.horizontal, 16)
    }

    private func send() {
        let targets = ready
        guard !running, !goal.isEmpty, !tooLong, !targets.isEmpty else { return }
        var profiles = [String: PersonaProfile]()
        for device in targets {
            let choice = resolution(device)
            guard choice != .needsChoice else { return }
            profiles[device.identifier] = choice.profile
        }
        manager.runGroup(goal, on: selected, profiles: profiles)
        if manager.groupRun?.requests.isEmpty == false { group.prompt = "" }
    }

    private func summary(_ progress: PhoneGroupRun.Progress, skipped: Int) -> String {
        [(progress.running, "running"), (progress.completed, "completed"), (progress.stopped, "stopped"),
         (progress.needsAttention, "need attention"), (skipped, "skipped")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }
}

private struct DeviceScreenCard: View {
    let device: Device
    let width: CGFloat
    let isSelected: Bool
    let selectingPhones: Bool
    let onToggle: () -> Void
    let onPrompt: () -> Void
    let onSettings: () -> Void

    @Environment(DeviceManager.self) private var deviceManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if device.isLive {
            let capture = deviceManager.screenCapture(for: device)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    if selectingPhones {
                        Button(action: onToggle) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title2)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isSelected ? "Deselect \(device.name)" : "Select \(device.name)")
                    }
                    Text(device.name)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    screenGlyph(capture)

                    Menu {
                        Button("Show Agent", action: onPrompt)
                        Button("Device Settings…", action: onSettings)
                        Divider()
                        if device.isConnected {
                            Button("Disconnect \(device.transport.displayName)") { deviceManager.disconnect(device) }
                        } else {
                            Button("Connect \(device.transport.displayName)") { deviceManager.connect(device) }
                                .disabled(device.connectionState == .pairing)
                        }
                        if capture.isRunning {
                            Button("Disconnect Screen") {
                                Task { await deviceManager.stopScreen(for: device) }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 20, height: 20)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focusEffectDisabled()
                    .accessibilityLabel("Options for \(device.name)")
                }

                Button(action: selectingPhones ? onToggle : onPrompt) {
                    screen(capture)
                        .frame(width: width - 20, height: (width - 20) * 19.5 / 9)
                        .background(Color.black.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Screen of \(device.name)")
                .help(selectingPhones ? "Toggle selection for \(device.name)" : "Give \(device.name) instructions")

                DeviceStatusRow(device: device, selectingPhones: selectingPhones, onPrompt: onPrompt)
            }
            .padding(10)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(.quaternary.opacity(0.35))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2)
            }
        }
    }

    private func screen(_ capture: PhoneScreenCaptureService) -> some View {
        let frame = capture.latestFrame.flatMap {
            capture.isRunning && $0.sourceID == deviceManager.verifiedScreens[device.identifier] ? $0 : nil
        }
        let hasFrame = frame != nil
        return Color.clear.overlay {
            ZStack {
                screenSkeleton
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25)) { content in
                        content.opacity(hasFrame ? 0 : 1)
                    }

                Color.clear.overlay {
                    if let frame {
                        Image(decorative: frame.cgImage, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .overlay {
                                PhoneInputMarker(session: deviceManager.promptSession(for: device))
                            }
                            .accessibilityHidden(true)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25)) { content in
                    content.opacity(hasFrame ? 1 : 0)
                }

                if !hasFrame && !capture.isStarting && !capture.isRunning {
                    screenPlaceholder(capture)
                }
            }
        }
    }

    private var screenSkeleton: some View {
        VStack(spacing: 0) {
            HStack {
                Capsule().frame(width: 34, height: 8)
                Spacer()
                Capsule().frame(width: 40, height: 8)
            }
            .padding(16)
            Spacer()
            RoundedRectangle(cornerRadius: 22)
                .frame(height: 64)
                .padding(10)
        }
        .foregroundStyle(Color.primary.opacity(0.06))
        .background(Color.primary.opacity(0.025))
        .accessibilityHidden(true)
    }

    private func screenPlaceholder(_ capture: PhoneScreenCaptureService) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(placeholderTitle(capture))
                .font(.headline)
            Text(placeholderMessage(capture))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    private func screenGlyph(_ capture: PhoneScreenCaptureService) -> some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
            let hasFrame = capture.isRunning && capture.latestFrame.map {
                $0.sourceID == deviceManager.verifiedScreens[device.identifier]
            } == true
            let isFresh = hasFrame && capture.latestFrame.map { context.date.timeIntervalSince($0.capturedAt) < 5 } == true
            let status = isFresh ? "Live screen" : hasFrame ? "Last screen" : capture.isStarting ? "Connecting screen…" : "Screen offline"
            Group {
                if capture.isStarting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "iphone.gen3")
                        .foregroundStyle(isFresh ? AnyShapeStyle(.green) : hasFrame ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                }
            }
            .frame(width: 20, height: 20)
            .help(status)
            .accessibilityLabel(status)
        }
    }

    private func placeholderTitle(_ capture: PhoneScreenCaptureService) -> String {
        if deviceManager.isScreenAutoConnectDisabled(for: device) { return "Screen disconnected" }
        if capture.authorizationStatus != .authorized { return "Screen access needed" }
        if capture.errorMessage != nil || deviceManager.screenConnectionErrors[device.identifier] != nil { return "Screen unavailable" }
        return capture.sources.isEmpty ? "Connect via USB" : "Set up this screen"
    }

    private func placeholderMessage(_ capture: PhoneScreenCaptureService) -> String {
        if deviceManager.isScreenAutoConnectDisabled(for: device) { return "Open screen settings to reconnect this iPhone’s live view." }
        if capture.authorizationStatus != .authorized {
            return "Open Device Settings and allow Camera access for this USB screen."
        }
        if let error = deviceManager.screenConnectionErrors[device.identifier] ?? capture.errorMessage { return error }
        return "Connect this iPhone by USB, unlock it, and confirm Trust to see its screen."
    }
}

enum DeviceInspectorSegment: String, CaseIterable {
    case agent, settings
    var title: String { rawValue.capitalized }
    var symbol: String { self == .agent ? "sparkles" : "gearshape" }
}

private struct DevicePromptInspector: View {
    let device: Device?
    let devices: [Device]
    @Binding var segment: DeviceInspectorSegment
    @Binding var group: PhoneGroupDraft
    @State private var singlePersonas: [String: Persona] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                if let device, device.isLive {
                    DeviceInspectorHeader(device: device, groupCount: segment == .agent && group.isOpen ? group.selection.count : nil)
                }
                Picker("Inspector", selection: $segment) {
                    ForEach(DeviceInspectorSegment.allCases, id: \.self) { option in
                        Label(option.title, systemImage: option.symbol).tag(option)
                    }
                }
                .labelsHidden()
                .labelStyle(.titleAndIcon)
                .pickerStyle(.segmented)
                .controlSize(.large)
            }
            .padding(16)

            if let device, device.isLive {
                switch segment {
                case .agent:
                    if group.isOpen {
                        PhoneGroupComposer(devices: devices, group: $group)
                    } else {
                        DevicePromptView(device: device, persona: $singlePersonas[device.identifier],
                                         openSettings: { segment = .settings }, selectPhones: {
                            if group.selection.isEmpty { group.selection.insert(device.identifier) }
                            if group.choices[device.identifier] == nil, let persona = singlePersonas[device.identifier],
                               persona.isLive, persona.taskProfile != nil {
                                group.choices[device.identifier] = .specific(persona.persistentModelID)
                            }
                            group.isOpen = true
                        })
                        .id(device.identifier)
                    }
                case .settings:
                    DeviceSettingsView(device: device)
                        .id(device.identifier)
                }
            } else {
                ContentUnavailableView("No iPhone Selected", systemImage: "iphone",
                    description: Text("Select a phone to view its agent and settings."))
            }
        }
        .background {
            RadialGradient(colors: [Color.accentColor.opacity(0.12), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 310)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: segment)
        .frame(minHeight: 0, maxHeight: .infinity)
        .inspectorColumnWidth(min: 320, ideal: 360, max: 460)
    }
}

private struct DeviceInspectorHeader: View {
    let device: Device
    let groupCount: Int?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: groupCount == nil ? "iphone" : "rectangle.stack")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .modifier(GlassField(radius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(groupCount == nil ? device.name : "Group objective")
                    .font(.title3.bold())
                    .lineLimit(1)
                    .textSelection(.enabled)
                HStack(spacing: 5) {
                    if let groupCount {
                        Text(groupCount == 1 ? "1 phone selected" : "\(groupCount) phones selected")
                    } else {
                        Circle().fill(device.connectionState.color).frame(width: 7, height: 7)
                        Text("\(device.transport.displayName) · \(device.connectionState.displayName)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            }
            Spacer(minLength: 0)
            PlannerMenu()
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .modifier(GlassField(radius: 15))
        }
    }
}

private struct DeviceActivityGlyph: View {
    let device: Device

    @Environment(DeviceManager.self) private var deviceManager

    var body: some View {
        Group {
            if deviceManager.activity(for: device) != nil || device.connectionState == .pairing {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: device.transport.symbolName)
                    .foregroundStyle(device.isConnected ? AnyShapeStyle(device.connectionState.color) : AnyShapeStyle(.tertiary))
            }
        }
        .frame(width: 20, height: 20)
    }
}

private struct PhoneInputMarker: View {
    let session: DevicePromptSession

    var body: some View {
        let activeInput = session.activeInput ?? (session.activeEntry?.steps.last?.observedEffect == nil ? session.activeEntry?.steps.last?.input : nil)
        if let input = activeInput, let point = target(input) {
            GeometryReader { geometry in
                Circle()
                    .fill(Color.accentColor.opacity(0.4))
                    .stroke(.white, lineWidth: 2)
                    .frame(width: 18, height: 18)
                    .shadow(radius: 2)
                    .position(x: geometry.size.width * point.x, y: geometry.size.height * point.y)
            }
            .allowsHitTesting(false)
        }
    }

    private func target(_ action: PhonePromptAction) -> CGPoint? {
        switch action {
        case .tap(let x, let y), .doubleTap(let x, let y), .longPress(let x, let y, _),
             .drag(let x, let y, _, _), .timedDrag(let x, let y, _, _, _, _, _):
            CGPoint(x: x, y: y)
        default: nil
        }
    }
}

private struct DeviceStatusRow: View {
    let device: Device
    let selectingPhones: Bool
    let onPrompt: () -> Void

    @Environment(DeviceManager.self) private var deviceManager

    private func status(_ session: DevicePromptSession) -> String {
        if let active = session.activeEntry {
            if let scriptProgress = active.scriptProgress { return scriptProgress }
            return active.workflow != nil ? active.message : "Working…"
        }
        if let activity = deviceManager.activity(for: device) { return activity.title }
        if selectingPhones, let reason = session.groupUnavailableReason { return reason }
        if let entry = session.entries.last, entry.status != .queued {
            if entry.isAgentRequest || entry.status == .completed, !entry.message.isEmpty { return entry.message }
            return "\(entry.status.displayName) · \(entry.message)"
        }
        if selectingPhones { return "Ready" }
        if deviceManager.runnerActive(for: device.descriptor) { return "USB runner connected" }
        return "\(device.transport.displayName) · \(device.connectionState.displayName)"
    }

    var body: some View {
        let session = deviceManager.promptSession(for: device)
        let text = status(session)
        HStack(spacing: 6) {
            Button(action: onPrompt) {
                HStack(spacing: 6) {
                    DeviceActivityGlyph(device: device)
                    Text(text)
                        .font(.caption)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.caption2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(text)
            .accessibilityLabel("Agent for \(device.name). \(text)")
            if session.isRunning {
                Button { session.cancel() } label: {
                    Image(systemName: "stop.circle.fill").font(.title3).foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop \(device.name)")
                .help("Stop only \(device.name)")
            }
        }
        .frame(minHeight: 30)
    }
}
