import SwiftData
import SwiftUI

struct ContentView: View {
    private enum Setup: String, Identifiable {
        case iphone, android, guide
        var id: Self { self }
    }

    @State private var setup: Setup?
    @State private var refresh = 0

    var body: some View {
        DeviceGalleryView(refresh: refresh)
            .navigationTitle("ShortReel")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { refresh += 1 } label: {
                        Label("Refresh Devices", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .help("Refresh Devices")
                    Menu {
                        Button("Connect iPhone…") { setup = .iphone }
                        Button("Connect Android…") { setup = .android }
                    } label: {
                        Label("Add Device", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .menuIndicator(.hidden)
                    .accessibilityLabel("Add Device")
                    .help("Add Device")
                    Button { setup = .guide } label: {
                        Label("iPhone setup guide", systemImage: "info.circle")
                            .labelStyle(.iconOnly)
                    }
                    .help("iPhone setup guide")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .connectShortReelDevice)) { _ in setup = .iphone }
            .sheet(item: $setup) { platform in
                switch platform {
                case .guide:
                    IPhoneSetupGuide { setup = .iphone }
                case .iphone: AddDeviceView()
                case .android:
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Connect an Android phone").font(.title2.bold())
                        Text("Connect the phone with a USB data cable, enable USB debugging in Developer options, and approve this Mac on the phone.")
                        Text(AndroidADB.executable == nil
                             ? "Android SDK Platform Tools are required on this Mac."
                             : "The phone appears in Devices once ShortReel detects the USB connection.")
                            .foregroundStyle(.secondary)
                        HStack { Spacer(); Button("Done") { setup = nil; refresh += 1 }.keyboardShortcut(.defaultAction) }
                    }
                    .padding(24)
                    .frame(width: 420)
                }
            }
    }
}

private struct IPhoneSetupGuide: View {
    @Environment(\.dismiss) private var dismiss
    let openSetup: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "iphone")
                    .font(.system(size: 27, weight: .medium))
                    .foregroundStyle(.tint)
                    .frame(width: 50, height: 56)
                    .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set up your iPhone").font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("View the screen over USB and control it over Bluetooth.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 24)
            .padding(.bottom, 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    step(1, "cable.connector", "Connect the USB cable",
                         "Unlock your iPhone and connect it to this Mac with a data cable. Tap Trust if prompted, then enter your passcode on the iPhone. Leave the cable connected.")
                    step(2, "hand.tap", "Turn on AssistiveTouch",
                         "On iPhone, open Settings → Accessibility → Touch → AssistiveTouch. Turn it on and keep that page open.")
                    step(3, "laptopcomputer", "Select your iPhone on this Mac",
                         "Click Connect iPhone below. Under Connected by USB, select your phone and click Enable Control. Allow Bluetooth access if asked.")
                    step(4, "antenna.radiowaves.left.and.right", "Pair with this Mac",
                         "Turn on Bluetooth on both devices. On the iPhone’s AssistiveTouch page, open Devices → Bluetooth Devices. Select this Mac and follow the prompts.")
                    step(5, "house", "Try the Home button",
                         "Look for “Live · USB and Bluetooth” on the card. Click Home and check that your iPhone leaves Settings. For a blank preview, choose + → Connect iPhone → USB screen → Allow screen access and refresh.")
                }
                .padding(.horizontal, 16)
                .background(.background.opacity(0.64), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)

            HStack {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction).glassAction()
                Spacer()
                Button("Connect iPhone…", action: openSetup)
                    .keyboardShortcut(.defaultAction).glassAction(primary: true)
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 568, height: min(616, (NSScreen.main?.visibleFrame.height ?? 760) - 80))
        .background {
            Color.clear.modifier(GlassField(radius: 24)).allowsHitTesting(false)
        }
        .presentationBackground(.clear)
    }

    private func step(_ number: Int, _ symbol: String, _ title: String, _ instruction: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if number > 1 { Divider().padding(.leading, 34) }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium)).foregroundStyle(.tint)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(number). \(title)").font(.headline)
                    Text(instruction).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 11)
            .accessibilityElement(children: .combine)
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
