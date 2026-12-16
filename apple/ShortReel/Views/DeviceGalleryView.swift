import SwiftData
import SwiftUI

private enum PhoneCardLayout {
    static let inset: CGFloat = 8
    static let screenRadius: CGFloat = 18
    static let screenAspect: CGFloat = 9 / 19.5
    static let outerRadius = screenRadius + inset
    static let fieldHeight = 2 * screenRadius
}

// Keep the live cards in one layout so SwiftUI can animate both sides of a USB change.
private struct DeviceCardGrid: Layout {
    let columns: Int
    let width: CGFloat
    let spacing: CGFloat

    private func rows(_ views: Subviews) -> [CGFloat] {
        stride(from: 0, to: views.count, by: columns).map { first in
            (first..<min(first + columns, views.count)).map { index in
                views[index].sizeThatFits(.init(width: width, height: nil)).height
            }.max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let heights = rows(subviews)
        return CGSize(width: CGFloat(columns) * (width + spacing) - spacing,
                      height: heights.reduce(0, +) + CGFloat(max(0, heights.count - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (row, height) in rows(subviews).enumerated() {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (width + spacing)
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                      proposal: .init(width: width, height: nil))
            }
            y += height + spacing
        }
    }
}

@MainActor @Observable private final class GalleryDrag {
    var source: String?
    var target: String?
    @ObservationIgnored var frames: [String: CGRect] = [:]

    func update(source: String, at point: CGPoint) {
        self.source = source
        target = frames.first { $0.value.contains(point) }?.key
    }

    func reset() {
        source = nil
        target = nil
    }
}

private enum GalleryDevice: Identifiable {
    case iphone(Device)
    case android(AndroidUSBDevice)

    var id: String {
        switch self {
        case .iphone(let device): "iphone/" + device.identifier
        case .android(let device): "android/" + device.id
        }
    }
}

struct DeviceGalleryView: View {
    let refresh: Int
    @Query(sort: \Device.createdAt) private var saved: [Device]
    @Environment(DeviceManager.self) private var manager
    @State private var android: [AndroidUSBDevice] = []
    @State private var adb = AndroidADB.executable
    @State private var discoveryError: String?
    private var iphones: [Device] { saved.filter { $0.isLive && $0.transport == .bluetoothHID && manager.attachedPhoneIDs[$0.identifier] != nil } }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag = GalleryDrag()
    @Namespace private var slots
    @AppStorage("deviceGallery.order") private var savedOrder = Data()

    private var order: [String] {
        (try? JSONDecoder().decode([String].self, from: savedOrder)) ?? []
    }

    private var devices: [GalleryDevice] {
        let attached = iphones.map(GalleryDevice.iphone) + android.map(GalleryDevice.android)
        let ranked = order.compactMap { id in attached.first { $0.id == id } }
        return ranked + attached.filter { device in !ranked.contains { $0.id == device.id } }
    }

    // Drop zones stay in their original grid slots while the cards slide between them.
    private func previewSlot(for id: String) -> String {
        let ids = devices.map(\.id)
        guard let source = drag.source, let target = drag.target,
              let from = ids.firstIndex(of: source), let to = ids.firstIndex(of: target) else { return id }
        var preview = ids
        preview.insert(preview.remove(at: from), at: to)
        return preview.firstIndex(of: id).map { ids[$0] } ?? id
    }

    private func move(_ id: String, onto target: String) -> Bool {
        let visible = devices.map(\.id)
        guard id != target, let from = visible.firstIndex(of: id),
              let to = visible.firstIndex(of: target) else { return false }
        var reordered = visible
        reordered.insert(reordered.remove(at: from), at: to)
        return save(reordered, replacing: visible)
    }

    private func save(_ reordered: [String], replacing visible: [String]) -> Bool {
        // Keep the slots of temporarily unplugged devices in the saved order.
        let known = order
        let slots = known + visible.filter { !known.contains($0) }
        let replacement = Dictionary(uniqueKeysWithValues: zip(visible, reordered))
        let result = slots.map { replacement[$0] ?? $0 }
        guard let data = try? JSONEncoder().encode(result) else { return false }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.26)) { savedOrder = data }
        return true
    }

    private var attachmentTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .offset(y: 12).combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .opacity),
            removal: .scale(scale: 0.92, anchor: .top).combined(with: .opacity)
        )
    }

    @ViewBuilder private func card(_ entry: GalleryDevice) -> some View {
        switch entry {
        case .iphone(let device):
            AppleRemoteCard(device: device, cardID: entry.id)
        case .android(let device):
            if let adb {
                AndroidRemoteCard(device: device, adb: adb, cardID: entry.id)
                    .id([device.id, device.transport ?? "", device.state])
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let count = iphones.count + android.count
            let spacing: CGFloat = 24
            let available = max(1, geo.size.width - 2 * spacing)
            let screenHeight = geo.size.height - 112 - PhoneCardLayout.fieldHeight - PhoneCardLayout.inset
            let width = min(available, min(440, max(300, screenHeight * PhoneCardLayout.screenAspect + 2 * PhoneCardLayout.inset)))
            let columns = min(max(1, count), max(1, Int((available + spacing) / (width + spacing))))
            ZStack {
                ScrollView {
                    DeviceCardGrid(columns: columns, width: width, spacing: spacing) {
                        ForEach(devices) { entry in
                            let slot = previewSlot(for: entry.id)
                            ZStack {
                                Color.clear
                                    .matchedGeometryEffect(id: entry.id, in: slots, properties: .position)
                                card(entry)
                                    .scaleEffect(!reduceMotion && drag.source == entry.id ? 1.018 : 1)
                                    .shadow(color: .black.opacity(drag.source == entry.id ? 0.16 : 0), radius: 8, y: 4)
                                    .matchedGeometryEffect(id: slot, in: slots, properties: .position, isSource: false)
                            }
                            .zIndex(drag.source == entry.id ? 1 : 0)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds in
                                drag.frames[entry.id] = bounds
                            }
                            .onDisappear { drag.frames.removeValue(forKey: entry.id) }
                            .transition(attachmentTransition)
                        }
                    }
                    .environment(drag)
                    .environment(\.commitCardMove, { id, target in _ = move(id, onto: target) })
                    .frame(maxWidth: .infinity).padding(spacing)
                    if count > 0, let discoveryError { Text(discoveryError).font(.caption).foregroundStyle(.secondary) }
                }
                if count == 0 {
                    ContentUnavailableView("Connect a device", systemImage: "iphone", description: Text(
                        discoveryError ?? "Connect an iPhone by USB and pair AssistiveTouch, or connect an Android phone with USB debugging enabled and authorize this Mac."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : .snappy(duration: 0.32),
                       value: Set(devices.map(\.id)))
        }
        .background {
            LinearGradient(colors: [Color.teal.opacity(0.12), .clear, Color.indigo.opacity(0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(Color(nsColor: .windowBackgroundColor))
                .ignoresSafeArea()
        }
        .task(id: refresh) { await manager.refreshDeviceScreens() }
        .task(id: refresh) {
            guard let adb else {
                discoveryError = "Android requires Android SDK Platform Tools on this Mac. For iPhone setup, choose File → Connect iPhone."
                return
            }
            while !Task.isCancelled {
                do {
                    android = try await AndroidADB.devices(adb).filter { $0.state != "offline" }
                    discoveryError = nil
                } catch {
                    if Task.isCancelled { return }
                    android = []
                    discoveryError = "Android USB discovery unavailable"
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }
}

private struct AppleRemoteCard: View {
    let device: Device
    let cardID: String
    @Environment(DeviceManager.self) private var manager
    var body: some View {
        let screen = manager.screenCapture(for: device)
        let route = manager.directRoute(for: device)
        let frame = screen.latestFrame.flatMap {
            screen.isRunning && $0.sourceID == manager.verifiedScreens[device.identifier] ? $0 : nil
        }
        let accessDenied = screen.authorizationStatus == .denied || screen.authorizationStatus == .restricted
        let screenError = accessDenied ? PhoneScreenCaptureError.permissionDenied.localizedDescription
            : manager.screenConnectionErrors[device.identifier] ?? screen.errorMessage
        RemoteCard(cardID: cardID, name: device.name, symbol: "iphone", frame: frame,
                   status: screenError != nil ? "Screen unavailable" : status(screen, frame: frame),
                   detail: screenError ?? manager.directInputErrors[device.identifier],
                   inputSession: [screen.streamID, manager.directConnectionID(for: device)], enabled: route != nil, menu: {
            Button(device.isConnected ? "Disconnect Bluetooth" : "Connect Bluetooth") {
                if device.isConnected { manager.disconnect(device) } else { manager.connect(device) }
            }
            Button("Refresh Screen") { Task { await manager.refreshDeviceScreens() } }
        }) { action, displayed in
            // The menu may have been open for several seconds. Resolve the
            // current frame on the same verified route when Paste is chosen.
            guard let route else { return false }
            return manager.drive(action == .home ? PhoneNavigation.homeSwipe : action,
                                 on: device, route: route, displayed: PhonePaste.isPaste(action) ? nil : displayed)
        }
    }

    private func status(_ screen: PhoneScreenCaptureService, frame: PhoneScreenPreview?) -> String {
        guard frame != nil else { return screen.isStarting ? "Connecting screen…" : "Waiting for USB screen" }
        guard device.isConnected else { return "Live screen · Bluetooth disconnected" }
        return manager.directInputStatus[device.identifier] ?? "Live · USB and Bluetooth"
    }
}

private struct AndroidRemoteCard: View {
    let device: AndroidUSBDevice
    let adb: URL
    let cardID: String
    @State private var screen = AndroidScreen()
    @State private var refresh = 0
    var body: some View {
        let session = screen.generation
        RemoteCard(cardID: cardID, name: device.name, symbol: "smartphone", frame: screen.frame,
                   status: device.state == "unauthorized" ? "Authorization needed" :
                    device.state == "device" ? screen.status : device.state.capitalized,
                   detail: device.state == "unauthorized" ? "Unlock this phone and approve USB debugging for this Mac." : screen.inputError,
                   inputSession: [session], enabled: device.state == "device" && screen.canSend, menu: {
            Button("Refresh Screen") { refresh += 1 }.disabled(device.state != "device")
        }) { action, frame in
            guard let transport = device.transport, session == screen.generation,
                  let displayed = PhonePaste.isPaste(action) ? screen.frame : frame else { return false }
            return screen.send(action, executable: adb, transport: transport, displayed: displayed)
        }.task(id: refresh) {
            if device.state == "device", let transport = device.transport {
                await screen.observe(adb, transport: transport)
            }
        }
    }
}

private struct RemoteCard<Actions: View>: View {
    let cardID: String
    let name: String
    let symbol: String
    let frame: PhoneScreenPreview?
    let status: String
    let detail: String?
    var inputSession: [UUID?] = []
    let enabled: Bool
    @ViewBuilder let menu: () -> Actions
    let dispatch: (PhonePromptAction, PhoneScreenPreview) -> Bool
    private struct Toast: Identifiable {
        let id = UUID()
        let message: String
    }
    @State private var toast: Toast?
    @State private var previewFocused = false

    private func send(_ action: PhonePromptAction, _ frame: PhoneScreenPreview) {
        _ = dispatch(action, frame)
    }

    private func forwardText(_ text: String) -> Bool {
        guard enabled, let frame else { return false }
        do {
            let literal = try PhonePaste.validated(text)
            guard dispatch(.typeText(literal), frame) else { return false }
            toast = nil
            return true
        } catch {
            toast = Toast(message: error.localizedDescription)
            return false
        }
    }

    private func pasteFromMac() {
        guard enabled, let frame else {
            toast = Toast(message: "Wait for the phone to be ready, then paste again.")
            return
        }
        do {
            let action = try PhonePaste.fromMac()
            toast = nil
            send(action, frame)
        } catch {
            toast = Toast(message: error.localizedDescription)
        }
    }

    @ViewBuilder private var pasteActions: some View {
        Button("Paste from Mac", action: pasteFromMac)
        Button("Paste from Device") {
            guard enabled, let frame else { return }
            toast = nil
            send(.press(.paste), frame)
        }
    }

    var body: some View {
        let screenShape = RoundedRectangle(cornerRadius: PhoneCardLayout.screenRadius, style: .continuous)
        VStack(alignment: .leading, spacing: PhoneCardLayout.inset) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(previewFocused ? Color.accentColor : Color.primary)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.headline).lineLimit(1)
                        Text(status).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
                .modifier(CardDragHandle(id: cardID))
                .help("Drag to reorder \(name)")
                Button {
                    if let frame { send(.home, frame) }
                } label: {
                    Image(systemName: "house").frame(width: 22, height: 20)
                }
                .glassAction()
                .disabled(!enabled || frame == nil)
                .accessibilityLabel("Home on \(name)")
                .help("Go Home on \(name)")
                Menu {
                    pasteActions.disabled(!enabled || frame == nil)
                    Divider()
                    if let detail {
                        Button("Show status details") { toast = Toast(message: detail) }
                        Divider()
                    }
                    menu()
                } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(name)")
                .help("Options for \(name)")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            ZStack {
                Color.black
                if let frame {
                    Image(decorative: frame.cgImage, scale: 1).resizable().scaledToFit()
                        .overlay {
                            PhonePreviewInput(preview: frame, enabled: enabled, pasteFromMac: pasteFromMac,
                                              focusChanged: { focused in
                                // AppKit can resign focus while SwiftUI replaces a disconnected screen.
                                DispatchQueue.main.async { previewFocused = focused }
                            }, send: send)
                        }
                }
            }
            .clipShape(screenShape)
            .contentShape(screenShape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name) screen")
            .accessibilityAddTraits(.isImage)
            .accessibilityScrollAction { edge in
                guard enabled, let frame else { return }
                // macOS maps AXScrollLeftByPage to .trailing and AXScrollRightByPage
                // to .leading. Move the finger opposite the requested scroll direction.
                let direction: PhoneSwipeDirection = switch edge {
                case .bottom: .up
                case .top: .down
                case .leading: .left
                case .trailing: .right
                }
                send(.swipe(direction), frame)
            }
            .accessibilityActions {
                if enabled, let frame {
                    pasteActions
                    ForEach(PhoneSwipeDirection.allCases, id: \.rawValue) { direction in
                        Button("Swipe \(direction.rawValue)") { send(.swipe(direction), frame) }
                    }
                }
            }
            .id(inputSession)
            .aspectRatio(PhoneCardLayout.screenAspect, contentMode: .fit)
            .overlay(alignment: .bottom) {
                if let toast {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(toast.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { self.toast = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss status details")
                    }
                    .padding(12)
                    .modifier(GlassField(radius: 12))
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: toast?.id)
            .onChange(of: detail, initial: true) { _, message in
                toast = message.map { Toast(message: $0) }
            }
            .task(id: toast?.id) {
                guard toast != nil else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                toast = nil
            }
            ForwardTextBar(name: name, enabled: enabled && frame != nil, forward: forwardText)
                .id(inputSession)
        }
        .padding(PhoneCardLayout.inset)
        .background {
            Color.clear
                .modifier(GlassField(radius: PhoneCardLayout.outerRadius))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }
}

private struct ForwardTextBar: View {
    let name: String
    let enabled: Bool
    let forward: (String) -> Bool
    @State private var draft = ""
    @State private var focused = false

    private func submit(_ text: String) -> Bool {
        guard enabled, forward(text) else { return false }
        draft = ""
        return true
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneCardLayout.screenRadius, style: .continuous)
        let remaining = DevicePromptPlanner.maximumTextLength - draft.count
        let ready = enabled && !draft.isEmpty
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .foregroundStyle(focused ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            PhoneTextInput(name: name, enabled: enabled, draft: $draft, focused: $focused, forward: submit)
                .frame(maxWidth: .infinity)
            if remaining <= 50 {
                Text("\(remaining)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("\(remaining) characters left")
            }
            Button { _ = submit(draft) } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ready ? Color.white : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(ready ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!ready)
            .accessibilityLabel("Forward to \(name)")
            .help("Forward text to \(name) (Return)")
        }
        .padding(.leading, 13)
        .padding(.trailing, 5)
        .frame(height: PhoneCardLayout.fieldHeight)
        .background(.background.opacity(0.5), in: shape)
    }
}

private extension EnvironmentValues {
    @Entry var commitCardMove: (String, String) -> Void = { _, _ in }
}

private struct CardDragHandle: ViewModifier {
    let id: String
    @Environment(GalleryDrag.self) private var drag
    @Environment(\.commitCardMove) private var commit
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragging = false

    func body(content: Content) -> some View {
        content.gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { event in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.23)) {
                    drag.update(source: id, at: event.location)
                }
            }
            .onEnded { event in
                drag.update(source: id, at: event.location)
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.23)) {
                    if let target = drag.target { commit(id, target) }
                    drag.reset()
                }
            })
            .onChange(of: dragging) { _, active in
                if !active && drag.source == id { drag.reset() }
            }
    }
}
