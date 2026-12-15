import SwiftData
import SwiftUI

struct DevicePromptView: View {
    let device: Device
    @Binding var persona: Persona?
    let openSettings: () -> Void
    let selectPhones: () -> Void

    @Environment(DeviceManager.self) private var deviceManager
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var composerFocused: Bool
    @State private var speech = PhoneSpeechInput()

    var body: some View {
        @Bindable var session = deviceManager.promptSession(for: device)
        let groupRunning = (deviceManager.groupProgress?.running ?? 0) > 0
        let target = speechTarget(session)
        VStack(spacing: 0) {
            DevicePromptHistory(device: device) { example in
                guard !speech.isActive, session.draft.isEmpty else { return }
                session.draft = example
                composerFocused = true
            }
            .frame(maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 10) {
                if let notice = notice(session) {
                    HStack {
                        Label(notice.text, systemImage: notice.symbol)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("composer-notice")
                        Spacer(minLength: 0)
                        Button("Settings", action: openSettings).glassAction()
                    }
                }
                HStack {
                    if session.isRunning {
                        let category = session.activeEntry?.persona?.category ?? "No persona"
                        Label(category, systemImage: "person.crop.circle")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .help(category)
                    } else {
                        TaskPersonaPicker(selection: $persona)
                            .disabled(speech.isActive)
                    }
                    Spacer(minLength: 4)
                    Button(groupRunning ? "Group Run" : "Select Phones", systemImage: "rectangle.stack", action: selectPhones)
                        .glassAction()
                        .fixedSize()
                        .disabled(speech.isActive)
                }
                VStack(alignment: .leading, spacing: 8) {
                    if speech.isActive {
                        Text(speech.preview.isEmpty ? (speech.target?.run == nil ? "Speak an objective for \(device.name)" : "Update \(device.name)’s task") : speech.preview)
                            .foregroundStyle(speech.preview.isEmpty ? .secondary : .primary)
                            .lineLimit(2...5)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        TextField("Give \(device.name) an objective…", text: $session.draft, axis: .vertical)
                            .textFieldStyle(.plain)
                            .lineLimit(2...5)
                            .font(.body)
                            .focused($composerFocused)
                            .onSubmit { send(session) }
                            .accessibilityLabel("Message for \(device.name)")
                    }
                    if let message = speech.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if speech.isActive {
                            speechStatus
                        } else if session.isRunning {
                            ProgressView().controlSize(.small)
                            Text(session.activeEntry?.workflow != nil ? (session.activeEntry?.message ?? "Working…") : "Working…")
                                .lineLimit(1)
                        } else if session.draft.count > DevicePromptPlanner.maximumPromptLength {
                            Text("Use up to \(DevicePromptPlanner.maximumPromptLength) characters.")
                                .foregroundStyle(.orange)
                        } else {
                            Label(session.canUseScreen ? "Live screen" : "Screen offline", systemImage: "iphone")
                        }
                        Spacer(minLength: 0)
                        microphone(session, enabled: target != nil)
                        if !speech.isActive || session.isRunning { sendButton(session) }
                    }
                    .foregroundStyle(.secondary)
                    .font(.caption)
                }
                .padding(13)
                .modifier(GlassField(radius: 20))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(composerFocused || speech.isActive ? 0.80 : 0), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .padding(16)
        }
        .onDisappear { speech.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && speech.phase == .listening) { speech.cancel() }
        }
        .onChange(of: target) { _, target in
            if speech.isActive, target != speech.target { speech.cancel("The target changed. Nothing was sent.") }
        }
        .onChange(of: speech.ready) { _, ready in
            guard ready else { return }
            let target = speechTarget(session)
            guard let text = speech.take(for: target) else { return }
            if let run = target?.run {
                if !session.steer(text, target: run) { speech.message = "Couldn’t update this task. Check its status." }
            } else {
                session.draft = text
                send(session)
            }
        }
    }

    private func speechTarget(_ session: DevicePromptSession) -> PhoneSpeechInput.Target? {
        guard device.isLive, session.agentUnavailableReason == nil else { return nil }
        let run = session.steeringTarget
        if session.isRunning {
            guard run != nil else { return nil }
        } else if let persona, !persona.isLive || persona.taskProfile == nil {
            return nil
        }
        return .init(device: device.identifier, session: ObjectIdentifier(session), run: run,
                     persona: run == nil ? persona?.taskProfile : session.activeEntry?.persona,
                     draft: run == nil ? session.draft : "")
    }

    @ViewBuilder private var speechStatus: some View {
        switch speech.phase {
        case .requesting: Text("Checking permissions…")
        case .listening:
            Label("Listening · sends when finished", systemImage: "waveform")
                .foregroundStyle(Color.accentColor)
                .lineLimit(2)
        case .finishing, .idle: Text("Finishing dictation…")
        }
    }

    @ViewBuilder private func microphone(_ session: DevicePromptSession, enabled: Bool) -> some View {
        if speech.isActive {
            Button("Cancel dictation", systemImage: "xmark") { speech.cancel() }
                .labelStyle(.iconOnly)
                .glassAction()
                .keyboardShortcut(.escape, modifiers: [])
                .help("Discard dictation")
            if speech.phase == .listening {
                Button("Finish and send", systemImage: "checkmark") { speech.finish() }
                    .labelStyle(.iconOnly)
                    .glassAction(primary: true)
                    .help("Finish dictation and send to \(device.name)")
            }
        } else {
            let label = session.isRunning ? "Dictate an update to \(device.name)’s task" : "Dictate and send to \(device.name)"
            Button(label, systemImage: "mic.fill") {
                guard let target = speechTarget(session) else { return }
                composerFocused = false
                speech.begin(target)
            }
            .labelStyle(.iconOnly)
            .glassAction()
            .disabled(!enabled)
            .help("\(label). Speech is transcribed on this Mac. Only the final text is sent.")
        }
    }

    private func send(_ session: DevicePromptSession) {
        guard !speech.isActive, canSubmit(session) else { return }
        speech.message = nil
        deviceManager.prepareVisionProvider()
        session.submit(persona: persona?.taskProfile)
    }

    @ViewBuilder
    private func sendButton(_ session: DevicePromptSession) -> some View {
        if session.isRunning {
            Button {
                speech.cancel()
                session.cancel()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.red, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(".", modifiers: .command)
            .accessibilityLabel("Stop")
            .help("Stop (⌘.)")
        } else {
            let enabled = canSubmit(session)
            Button {
                send(session)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(enabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!enabled)
            .accessibilityLabel("Send")
            .help("Send to \(device.name) (Return)")
        }
    }

    private func notice(_ session: DevicePromptSession) -> (text: String, symbol: String)? {
        if session.isRunning { return nil }
        if !device.isLive { return ("This iPhone is no longer available.", "exclamationmark.triangle") }
        if let reason = session.agentUnavailableReason { return (reason, "exclamationmark.triangle") }
        return nil
    }

    private func canSubmit(_ session: DevicePromptSession) -> Bool {
        device.isLive
            && (persona == nil || (persona?.isLive == true && persona?.taskProfile != nil))
            && session.agentUnavailableReason == nil
            && !session.isRunning
            && session.draft.count <= DevicePromptPlanner.maximumPromptLength
            && !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct TaskPersonaPicker: View {
    @Binding var selection: Persona?
    @Query(sort: \Persona.displayName) private var personas: [Persona]
    @State private var addingPersona = false

    var body: some View {
        let available = personas.filter { $0.isLive && $0.taskProfile != nil }
        Menu {
            Picker("Persona", selection: $selection) {
                Text("No persona").tag(Persona?.none)
                ForEach(available, id: \.persistentModelID) { persona in
                    Text(persona.label).tag(Persona?.some(persona))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("Add Persona…", systemImage: "person.badge.plus") { addingPersona = true }
        } label: {
            Label(selection?.label ?? "No persona", systemImage: "person.crop.circle")
                .lineLimit(1)
        }
        .menuStyle(.button)
        .glassAction()
        .accessibilityLabel("Task persona")
        .accessibilityValue(selection?.label ?? "No persona")
        .help("Choose a persona for this request or create a new one.")
        .onChange(of: available.map(\.persistentModelID)) { _, ids in
            if let selection, !ids.contains(selection.persistentModelID) { self.selection = nil }
        }
        .sheet(isPresented: $addingPersona) {
            AddPersonaView { selection = $0 }
        }
    }
}

struct DevicePromptHistory: View {
    let device: Device

    @Environment(DeviceManager.self) private var deviceManager
    var chooseExample: (String) -> Void

    var body: some View {
        let session = deviceManager.promptSession(for: device)

        if session.entries.isEmpty {
            ViewThatFits(in: .vertical) {
                VStack(spacing: 16) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 58, height: 58)
                        .modifier(GlassField(radius: 22))
                        .accessibilityHidden(true)
                    Text("What should \(device.name) do?")
                        .font(.title3.bold())
                        .multilineTextAlignment(.center)
                    if session.draft.isEmpty {
                        VStack(spacing: 8) {
                            example("Open Safari", symbol: "safari")
                            example("What’s on screen?", symbol: "viewfinder")
                        }
                    }
                }
                .padding(20)
                .fixedSize(horizontal: false, vertical: true)
                Color.clear
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(session.entries) { entry in
                            ChatTranscriptEntry(entry: entry)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .defaultScrollAnchor(.bottom)
                .task(id: scrollRevision(session)) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .id(device.identifier)
        }
    }

    private func example(_ text: String, symbol: String) -> some View {
        Button { chooseExample(text) } label: {
            HStack {
                Label(text, systemImage: symbol)
                Spacer()
                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
        }
        .glassAction()
        .help("Insert this objective without sending")
    }

    private func scrollRevision(_ session: DevicePromptSession) -> Int {
        var hasher = Hasher()
        for entry in session.entries {
            hasher.combine(entry.id)
            hasher.combine(entry.status)
            if !entry.status.isActive { hasher.combine(entry.message) }
        }
        return hasher.finalize()
    }
}

private struct ChatTranscriptEntry: View {
    let entry: DevicePromptEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChatBubble(.outgoing) {
                if let workflow = entry.workflow {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.scriptTitle ?? workflow.title)
                        DisclosureGroup("Task details") { Text(entry.prompt).font(.caption) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        if let profile = entry.persona {
                            Label(profile.category, systemImage: "person.crop.circle").font(.caption.bold())
                        }
                        Text(entry.prompt)
                    }
                }
            }

            // The composer owns progress and Stop. Only terminal replies belong in chat.
            if !entry.status.isActive, entry.status != .queued, !entry.message.isEmpty {
                ChatBubble(.incoming) { Text(entry.message) }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Only mounted when `showChainOfThought` is enabled; subscribes to the off-main-thread
/// `PhoneThoughtBuffer` on demand and unsubscribes automatically when hidden.
struct ChainOfThoughtSection: View {
    let entry: DevicePromptEntry
    let thoughtLog: PhoneThoughtBuffer

    @State private var thoughts: [PhoneThoughtEntry] = []

    var body: some View {
        let activities = entry.activities
        let hasLegacy = !activities.isEmpty || !entry.sentActions.isEmpty || entry.metrics != nil
        if !thoughts.isEmpty || hasLegacy || entry.status.isActive {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    if !thoughts.isEmpty {
                        ForEach(thoughts) { item in
                            switch item.kind {
                            case .reasoning:
                                Text(item.text)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            case .action:
                                actionRow(item.text)
                            case .timing:
                                Divider()
                                Text(item.text)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        }
                    } else if entry.status.isActive {
                        Text("Thinking…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if hasLegacy {
                        ForEach(activities) { activity in
                            if activity.details.isEmpty {
                                actionRow(activity.title)
                            } else {
                                DisclosureGroup {
                                    Text(activity.details.joined(separator: "\n\n"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 4)
                                        .textSelection(.enabled)
                                } label: {
                                    actionRow(activity.title)
                                }
                                .accessibilityHint("Show evidence")
                            }
                        }
                        ForEach(Array(entry.sentActions.enumerated()), id: \.offset) { _, sent in
                            actionRow(sent)
                        }
                        if let metrics = entry.metrics {
                            Divider()
                            Text(String(format: "%.2fs elapsed · %d model calls", metrics.elapsedSeconds, metrics.visionCalls))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                    }
                }
                .padding(.top, 8)
                .textSelection(.enabled)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                    Text("Chain of thought")
                        .fontWeight(.medium)
                        .fixedSize()
                    if let latest = latestSummary {
                        Text(latest)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .font(.callout)
            .disclosureGroupStyle(InspectorDisclosureStyle())
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            .task(id: entry.id) {
                thoughts = thoughtLog.entries(for: entry.id)
                for await _ in thoughtLog.updates(for: entry.id) {
                    guard !Task.isCancelled else { break }
                    thoughts = thoughtLog.entries(for: entry.id)
                }
            }
        }
    }

    private var latestSummary: String? {
        if let last = thoughts.last(where: { $0.kind == .action }) {
            return Self.actionTitle(last.text)
        }
        if let last = entry.activities.last?.title ?? entry.sentActions.last {
            return Self.actionTitle(last)
        }
        return entry.status.isActive ? "Thinking…" : nil
    }

    private func actionRow(_ title: String) -> some View {
        Label(Self.actionTitle(title), systemImage: Self.actionSymbol(title))
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private static func actionTitle(_ action: String) -> String {
        action.lowercased().hasPrefix("type") ? "Type text" : action
    }

    private static func actionSymbol(_ action: String) -> String {
        let lower = action.lowercased()
        if lower.hasPrefix("go home") || lower == "home" { return "house" }
        if lower.hasPrefix("tap") || lower.hasPrefix("double tap") || lower.hasPrefix("long press") { return "hand.tap" }
        if lower.hasPrefix("swipe") || lower.hasPrefix("drag") { return "hand.draw" }
        if lower.hasPrefix("type") || lower.hasPrefix("press") { return "keyboard" }
        if lower.hasPrefix("open") { return "app" }
        if lower.hasPrefix("search") { return "magnifyingglass" }
        if lower.hasPrefix("wait") { return "clock" }
        return "viewfinder"
    }
}

private enum ChatBubbleRole {
    case outgoing, incoming
}

private struct ChatBubble<Content: View>: View {
    let role: ChatBubbleRole
    @ViewBuilder let content: Content

    init(_ role: ChatBubbleRole, @ViewBuilder content: () -> Content) {
        self.role = role
        self.content = content()
    }

    private var alignment: Alignment { role == .outgoing ? .trailing : .leading }

    var body: some View {
        content
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(role == .outgoing ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(
                role == .outgoing ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .frame(maxWidth: 300, alignment: alignment)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

struct PlannerMenu: View {
    @Environment(DeviceManager.self) private var deviceManager
    @State private var editingModel = false
    @State private var editingProvider: PhoneVisionProvider = .defaultProvider
    @State private var modelDraft = ""

    var body: some View {
        let running = deviceManager.isAnyPromptRunning
        Menu {
            ForEach(deviceManager.availableVisionProviders) { provider in
                if provider.defaultModel != nil {
                    Menu {
                        Picker("Model", selection: modelSelection(for: provider)) {
                            ForEach(provider.modelChoices, id: \.self) { model in
                                Text(model).tag(model)
                            }
                            let current = deviceManager.visionModel(for: provider)
                            if !provider.modelChoices.contains(current) {
                                Text(current).tag(current)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                        .disabled(running)
                        Divider()
                        Button("Custom Model…") {
                            editingProvider = provider
                            modelDraft = deviceManager.visionModel(for: provider)
                            editingModel = true
                        }
                        .disabled(running)
                    } label: {
                        providerLabel(provider)
                    }
                    .disabled(running)
                } else {
                    Button {
                        deviceManager.visionProvider = provider
                    } label: {
                        providerLabel(provider)
                    }
                    .disabled(running)
                }
            }

            let missing = PhoneVisionProvider.allCases.filter { !deviceManager.isVisionProviderInstalled($0) }
            if !missing.isEmpty {
                Divider()
                ForEach(missing) { provider in
                    Button("\(provider.displayName) (Not Installed)") {}
                        .disabled(true)
                }
            }


        } label: {
            Label(deviceManager.visionProvider.displayName, systemImage: "sparkles")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
        .help(deviceManager.visionProvider.screenRequestDescription)
        .sheet(isPresented: $editingModel) {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(editingProvider.displayName) Model").font(.title2)
                TextField("Model ID or alias", text: $modelDraft)
                    .textFieldStyle(.roundedBorder)
                Text("Use a model with image support available through your \(editingProvider.displayName) login.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel", role: .cancel) { editingModel = false }
                    Spacer()
                    Button("Use Model") {
                        deviceManager.visionProvider = editingProvider
                        deviceManager.setVisionModel(modelDraft, for: editingProvider)
                        editingModel = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!PhoneVisionProvider.isValidModel(modelDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                        || deviceManager.isAnyPromptRunning)
                }
            }
            .padding(24)
            .frame(width: 380)
        }
    }

    @ViewBuilder
    private func providerLabel(_ provider: PhoneVisionProvider) -> some View {
        if provider == deviceManager.visionProvider {
            Label(provider.displayName, systemImage: "checkmark")
        } else {
            Text(provider.displayName)
        }
    }

    private func modelSelection(for provider: PhoneVisionProvider) -> Binding<String> {
        Binding(
            get: { deviceManager.visionModel(for: provider) },
            set: { model in
                deviceManager.visionProvider = provider
                deviceManager.setVisionModel(model, for: provider)
            }
        )
    }

}
