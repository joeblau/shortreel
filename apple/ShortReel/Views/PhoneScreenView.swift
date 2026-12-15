import AVFoundation
import SwiftUI

struct PhoneScreenView: View {
    let device: Device

    @Environment(DeviceManager.self) private var deviceManager
    @State private var selectedSourceID = ""
    @State private var busy = false
    @State private var setupError: String?

    var body: some View {
        let capture = deviceManager.screenCapture(for: device)
        let prompt = deviceManager.promptSession(for: device)

        InspectorSection("Phone Screen", symbol: "rectangle.on.rectangle") {
            if capture.isRunning {
                HStack {
                    Text(deviceManager.visionProvider == .onDevice ? "USB · On this Mac" : "USB screen")
                    Spacer()
                    InspectorStatus(title: "Live", color: .green)
                }
            } else if capture.isStarting {
                Label("Starting live view…", systemImage: "iphone")
            } else if capture.authorizationStatus == .restricted {
                Text("Camera access is restricted on this Mac. ShortReel needs it for USB video.")
                    .foregroundStyle(.secondary)
            } else if capture.authorizationStatus != .authorized {
                Text("Allow Camera access on this Mac to see the iPhone’s USB screen. Bluetooth controls work separately.")
                    .foregroundStyle(.secondary)
            } else if capture.sources.isEmpty {
                Text("Connect \(device.name) by USB, unlock it, then tap Trust on the phone and refresh.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Screen", selection: $selectedSourceID) {
                    Text("Choose an iPhone").tag("")
                    ForEach(capture.sources) { source in
                        Text(source.name).tag(source.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Screen for \(device.name)")
                .frame(maxWidth: .infinity)
                .disabled(busy || prompt.isRunning)
            }

            HStack(spacing: 8) {
                if capture.isRunning {
                    Button("Disconnect Screen") {
                        Task { await deviceManager.stopScreen(for: device) }
                    }
                    .glassAction()
                } else if capture.authorizationStatus == .notDetermined {
                    Button("Allow Screen Access", systemImage: "video") {
                        Task {
                            busy = true
                            _ = await capture.requestCameraAuthorization()
                            await refresh()
                            busy = false
                        }
                    }
                    .glassAction(primary: true)
                    .disabled(busy)
                } else if capture.authorizationStatus == .denied || capture.authorizationStatus == .restricted {
                    Button("Camera Settings", systemImage: "gearshape") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .glassAction(primary: true)
                } else if !capture.sources.isEmpty {
                    Button("Connect Screen") {
                        Task {
                            busy = true
                            setupError = nil
                            defer { busy = false }
                            do { try await deviceManager.connectScreen(for: device, sourceID: selectedSourceID) }
                            catch is CancellationError { }
                            catch { setupError = error.localizedDescription }
                        }
                    }
                    .glassAction(primary: true)
                    .disabled(selectedSourceID.isEmpty || busy || capture.isStarting || prompt.isRunning)
                }

                if busy || capture.isStarting {
                    Spacer(minLength: 0)
                    ProgressView().controlSize(.small)
                } else {
                    let onlyRefresh = capture.authorizationStatus == .authorized && !capture.isRunning && capture.sources.isEmpty
                    if !onlyRefresh { Spacer(minLength: 0) }
                    Button { Task { await refresh() } } label: {
                        if onlyRefresh {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .glassAction()
                    .accessibilityLabel("Refresh screens")
                    .help("Refresh screens")
                    .disabled(prompt.isRunning)
                }
            }

            if let error = setupError ?? deviceManager.screenConnectionErrors[device.identifier] ?? capture.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = deviceManager.visionUnavailabilityReason {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: device.identifier) { await refresh() }
        .onChange(of: capture.sources) { _, _ in
            guard !busy else { return }
            Task { await refresh() }
        }
        .onChange(of: device.isConnected) { _, connected in
            guard connected, !busy else { return }
            Task { await refresh() }
        }
    }

    @MainActor private func refresh() async {
        guard device.isLive else { return }
        busy = true
        setupError = nil
        defer { busy = false }
        await deviceManager.refreshDeviceScreens()
        guard device.isLive, !Task.isCancelled else { return }
        let capture = deviceManager.screenCapture(for: device)
        let previousSource = capture.selectedSourceID.flatMap { selected in
            capture.sources.contains(where: { $0.id == selected }) ? selected : nil
        }
        selectedSourceID = previousSource ?? deviceManager.matchingScreenSource(for: device) ?? ""
    }
}
