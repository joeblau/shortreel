import SwiftData
import SwiftUI

struct DeviceSettingsView: View {
    let device: Device

    @Query(sort: \Persona.createdAt) private var personas: [Persona]
    @Environment(DeviceManager.self) private var deviceManager
    @State private var testedDeviceID: PersistentIdentifier?

    private var boundAgents: [Persona] {
        personas.filter { $0.isLive && $0.device == device }
    }

    private var otherAgents: [Persona] {
        personas.filter { $0.isLive && $0.device != device }
    }

    var body: some View {
        if device.isLive {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PhoneScreenView(device: device)
                    connection
                    agentSection
                    personasSection
                    InspectorSection("Automation", symbol: "switch.2", collapsible: true) {
                        automation
                    }
                    InspectorSection("iPhone Runner", symbol: "bolt.horizontal", collapsible: true) {
                        Text(deviceManager.phoneRunners.status(for: device.identifier))
                            .textSelection(.enabled)
                        Button("Retry Runner", systemImage: "arrow.clockwise") {
                            Task { await deviceManager.phoneRunners.retry(device.identifier) }
                        }
                        .glassAction()
                        .disabled(deviceManager.promptSession(for: device).isRunning)
                    }
                    InspectorSection("Device details", symbol: "info.circle", collapsible: true) {
                        LabeledContent("Model", value: device.modelName)
                        LabeledContent("Connection", value: device.transport.displayName)
                        if let lastSeen = device.lastSeen {
                            LabeledContent("Last connected") {
                                Text(lastSeen, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(device.transport.identifierLabel)
                            Text(device.identifier)
                                .font(.system(.callout, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var connection: some View {
        InspectorSection("Connection", symbol: device.transport.symbolName) {
            HStack {
                Text(device.transport.displayName)
                Spacer()
                if device.connectionState == .pairing { ProgressView().controlSize(.small) }
                InspectorStatus(title: device.connectionState.displayName, color: device.connectionState.color)
            }
            if device.isConnected {
                HStack {
                    if device.transport == .bluetoothHID {
                        Button("Test Pointer", systemImage: "cursorarrow.motionlines") {
                            testedDeviceID = device.persistentModelID
                            deviceManager.testControl(device)
                        }
                        .glassAction()
                        .help("Test pointer movement on this phone")
                        .disabled(deviceManager.promptSession(for: device).isRunning)
                    }
                    Spacer(minLength: 0)
                    Button("Disconnect") { deviceManager.disconnect(device) }
                        .glassAction()
                }
            } else {
                Button("Connect") { deviceManager.connect(device) }
                    .glassAction(primary: true)
                    .disabled(device.connectionState == .pairing)
            }
            if device.transport == .bluetoothHID, device.isConnected {
                DisclosureGroup("AssistiveTouch") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("For one-press Home on this iPhone, go to Settings → Accessibility → Touch → AssistiveTouch → Devices. Select the paired device and set Button 2 to Home if available.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Open Menu also works if Home is visible in the menu. Start the test inside an app with the menu closed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Test Button 2", systemImage: "hand.tap") {
                            testedDeviceID = device.persistentModelID
                            deviceManager.testControl(device, menu: true)
                        }
                        .glassAction()
                        .help("Press Button 2 once and check this iPhone’s USB preview for Home or the menu")
                        .disabled(deviceManager.promptSession(for: device).isRunning || !deviceManager.screenCapture(for: device).isRunning)
                    }
                    .padding(.top, 6)
                }
            }
            if let error = deviceManager.connectionErrors[device.identifier] {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if testedDeviceID == device.persistentModelID, let status = deviceManager.controlTestStatus[device.identifier] {
                Text(status).foregroundStyle(.secondary)
            }
        }
    }

    private var agentSection: some View {
        @Bindable var manager = deviceManager
        return InspectorSection("Agent", symbol: "sparkles") {
            Toggle("Show chain of thought", isOn: $manager.showChainOfThought)
                .toggleStyle(.switch)
            let session = manager.promptSession(for: device)
            if manager.showChainOfThought, let entry = session.activeEntry ?? session.entries.last {
                ChainOfThoughtSection(entry: entry, thoughtLog: session.thoughtLog)
                    .id(entry.id)
            }
        }
    }

    private var personasSection: some View {
        InspectorSection("Personas", symbol: "person.2") {
            if boundAgents.isEmpty {
                Text("No preferred personas for this phone.")
                    .foregroundStyle(.secondary)
            }
            ForEach(boundAgents, id: \.persistentModelID) { persona in
                HStack(spacing: 10) {
                    Text(persona.initials)
                        .font(.caption.bold())
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 32, height: 32)
                        .background(Color.accentColor.opacity(0.12), in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(persona.label).fontWeight(.medium)
                        if !persona.narrative.isEmpty {
                            Text(persona.narrative)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                    Button("Unassign") { deviceManager.unbind(persona) }
                        .glassAction()
                        .controlSize(.small)
                        .accessibilityLabel("Unassign \(persona.label)")
                }
            }
            if !otherAgents.isEmpty {
                Menu {
                    ForEach(otherAgents, id: \.persistentModelID) { persona in
                        Button(persona.label) { deviceManager.bind(device, to: persona) }
                    }
                } label: {
                    Label("Assign Persona", systemImage: "plus")
                }
                .menuStyle(.button)
                .glassAction()
            } else if boundAgents.isEmpty {
                Text("Create one in Personas to assign it here.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var automation: some View {
        let session = deviceManager.promptSession(for: device)
        DeviceRunQueueView(session: session)
        Button("Test App Switcher", systemImage: "rectangle.on.rectangle") {
            session.submit(testAppSwitcher: true)
        }
        .glassAction()
        .disabled(!device.isConnected || session.isRunning || !session.canUseScreen)
        Text("Opens the App Switcher and checks the screen for app previews. See Agent for the result.")
            .foregroundStyle(.secondary)
        Divider()
        Button("Set Auto-Lock to Never", systemImage: "lock.open") {
            deviceManager.disableAutoLock(device)
        }
        .glassAction()
        .disabled(!device.isConnected || session.isRunning)
        Text("Changes Auto-Lock in iPhone Settings over Bluetooth. The phone will stay unlocked until you lock it.")
            .foregroundStyle(.secondary)
        if let status = deviceManager.autoLockStatus[device.identifier] {
            Text(status)
        }
    }
}

struct InspectorStatus: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.10), in: Capsule())
    }
}

struct InspectorSection<Content: View>: View {
    let title: String
    let symbol: String
    let collapsible: Bool
    let content: Content

    init(_ title: String, symbol: String, collapsible: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.collapsible = collapsible
        self.content = content()
    }

    private var heading: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if collapsible {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 10) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                } label: {
                    heading.frame(maxWidth: .infinity, alignment: .leading)
                }
                .disclosureGroupStyle(InspectorDisclosureStyle())
            } else {
                heading
                content
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shape.fill(Color.primary.opacity(0.045))
                .overlay { shape.strokeBorder(.primary.opacity(0.08)) }
                .allowsHitTesting(false)
        }
    }
}

struct InspectorDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded { configuration.content }
        }
    }
}
