import SwiftData
import SwiftUI

struct ContentView: View {
    @Query(sort: \Persona.createdAt) private var personas: [Persona]
    @State private var selectedSection: Section = .devices
    @State private var showAddDevice = false
    @State private var showAddPersona = false
    @State private var selectedPersonaID: PersistentIdentifier?
    @State private var showPersonaInspector = false

    private enum Section: String, CaseIterable, Identifiable {
        case devices = "Devices"
        case personas = "Personas"

        var id: Self { self }
    }

    var body: some View {
        Group {
            switch selectedSection {
            case .devices:
                DeviceGalleryView {
                    showAddDevice = true
                }
            case .personas:
                personasView
            }
        }
        .navigationTitle("ShortReel")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Section", selection: $selectedSection) {
                    ForEach(Section.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if selectedSection == .personas {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAddPersona = true
                    } label: {
                        Label("Add Persona", systemImage: "plus")
                    }
                    .help("Add Persona")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if !showPersonaInspector, selectedPersonaID == nil {
                            selectedPersonaID = personas.first { $0.isLive }?.persistentModelID
                        }
                        showPersonaInspector.toggle()
                    } label: {
                        Label(showPersonaInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing")
                    }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help(showPersonaInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
                }
            }
        }
        .sheet(isPresented: $showAddDevice) {
            AddDeviceView(defaultPersona: personas.first { $0.isLive && $0.persistentModelID == selectedPersonaID })
        }
        .sheet(isPresented: $showAddPersona) {
            AddPersonaView()
        }
    }

    private var personasView: some View {
        let livePersonas = personas.filter(\.isLive)

        return Group {
            if livePersonas.isEmpty {
                ContentUnavailableView(
                    "No Personas",
                    systemImage: "person.crop.circle",
                    description: Text("Add a type of person to guide tasks on any phone.")
                )
            } else {
                Table(livePersonas, selection: $selectedPersonaID) {
                    TableColumn("Category", value: \Persona.displayName)
                    TableColumn("Task profile") { persona in
                        Text(persona.narrative.isEmpty ? "No profile" : persona.narrative.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    TableColumn("Device") { persona in
                        Text(persona.boundDeviceName.isEmpty ? "Unassigned" : persona.boundDeviceName)
                    }
                    TableColumn("Status") { persona in
                        Text(persona.isActive ? "Active" : "Paused")
                            .foregroundStyle(persona.isActive ? .primary : .secondary)
                    }
                }
            }
        }
        .onChange(of: selectedPersonaID) { _, selection in
            showPersonaInspector = selection != nil
        }
        .onChange(of: showPersonaInspector) { _, presented in
            if !presented { selectedPersonaID = nil }
        }
        .onChange(of: livePersonas.map(\.persistentModelID)) { _, ids in
            if let selectedPersonaID, !ids.contains(selectedPersonaID) {
                self.selectedPersonaID = nil
            }
        }
        .inspector(isPresented: $showPersonaInspector) {
            Group {
                if let persona = livePersonas.first(where: { $0.persistentModelID == selectedPersonaID }) {
                    PersonaInspector(persona: persona) {
                        showAddDevice = true
                    }
                        .id(persona.persistentModelID)
                } else {
                    ContentUnavailableView("No Persona Selected", systemImage: "person.crop.circle", description: Text("Select a persona to configure it."))
                }
            }
            .inspectorColumnWidth(min: 320, ideal: 360, max: 460)
        }
    }
}

private struct PersonaInspector: View {
    @Bindable var persona: Persona
    var onConnectDevice: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(WarmUpAgent.self) private var agent
    @Query(sort: \Device.createdAt) private var devices: [Device]
    @State private var saveError: String?

    var body: some View {
        if persona.isLive {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    PersonaEditorHeader(creating: false)
                        .padding(16)
                    PersonalityEditor(category: $persona.displayName, brief: $persona.personalityBrief, narrative: $persona.narrative)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)

                    VStack(alignment: .leading, spacing: 14) {
                        if devices.contains(where: \.isLive) {
                            PersonaDevicePicker(devices: devices, selection: $persona.device)
                        } else {
                            Button("Connect iPhone", systemImage: "iphone", action: onConnectDevice)
                                .glassAction()
                        }
                        Toggle("Active", isOn: $persona.isActive)
                            .toggleStyle(.switch)
                        if let saveError {
                            Label(saveError, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.red)
                            Button("Retry", action: save).glassAction()
                        } else {
                            Text("Changes are saved automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .onChange(of: [persona.displayName, persona.narrative, persona.personalityBrief]) { _, _ in
                save()
            }
            .onChange(of: persona.device?.persistentModelID) { _, _ in
                persona.deviceName = persona.device?.name ?? ""
                save()
            }
            .onChange(of: persona.isActive) { _, active in
                if active { agent.resume(persona: persona) }
                else { agent.pause(persona: persona) }
                save()
            }
        }
    }

    private func save() {
        guard persona.isLive else { return }
        do {
            try modelContext.save()
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

struct AddPersonaView: View {
    var onCreated: (Persona) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Device.createdAt) private var devices: [Device]
    @State private var displayName = ""
    @State private var narrative = ""
    @State private var personalityBrief = ""
    @State private var device: Device?
    @State private var saveError: String?

    private var trimmedName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PersonaEditorHeader(creating: true)
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PersonalityEditor(category: $displayName, brief: $personalityBrief, narrative: $narrative,
                                      focusOnAppear: true)
                    if devices.contains(where: \.isLive) {
                        PersonaDevicePicker(devices: devices, selection: $device)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .glassAction()
                Spacer()
                Button("Add Persona", action: save)
                    .keyboardShortcut(.defaultAction)
                    .glassAction(primary: true)
                    .disabled(trimmedName.isEmpty)
            }
            .controlSize(.extraLarge)
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .padding(.bottom, 20)
        }
        .frame(width: 500, height: devices.contains(where: \.isLive) ? 618 : 574)
        .background {
            ZStack {
                RadialGradient(colors: [Color.accentColor.opacity(0.14), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 380)
                RadialGradient(colors: [Color.accentColor.opacity(0.07), .clear],
                               center: .bottomTrailing, startRadius: 0, endRadius: 280)
            }
            .allowsHitTesting(false)
        }
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        let selectedDevice = device.flatMap { $0.isLive ? $0 : nil }
        let persona = Persona(
            displayName: trimmedName,
            deviceName: selectedDevice?.name ?? "",
            narrative: narrative.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        modelContext.insert(persona)
        persona.device = selectedDevice
        persona.personalityBrief = personalityBrief

        do {
            try modelContext.save()
            onCreated(persona)
            dismiss()
        } catch {
            modelContext.delete(persona)
            saveError = "Couldn’t save the persona. \(error.localizedDescription)"
        }
    }
}
