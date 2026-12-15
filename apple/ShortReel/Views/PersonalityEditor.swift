import SwiftUI

// Use system glass where available and an opaque field when transparency is reduced.
struct GlassField: ViewModifier {
    var radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular, in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(.secondary, lineWidth: 1).allowsHitTesting(false)
                    } else {
                        shape.strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.25), .white.opacity(0.03), .clear, .white.opacity(0.10)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        ).allowsHitTesting(false)
                    }
                }
        } else {
            content.background(Color(nsColor: .textBackgroundColor), in: shape)
                .overlay { shape.stroke(.secondary.opacity(contrast == .increased ? 1 : 0.35)) }
        }
    }
}

extension View {
    @ViewBuilder func glassAction(primary: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if primary { self.buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(Color.accentColor) }
            else { self.buttonStyle(.glass).buttonBorderShape(.capsule) }
        } else {
            if primary { self.buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
            else { self.buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
    }
}

struct PersonaEditorHeader: View {
    var creating: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: creating ? "person.crop.circle.badge.plus" : "person.crop.circle")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .modifier(GlassField(radius: 22))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(creating ? "Add Persona" : "Persona")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                if creating {
                    Text("Use the same persona across apps and phones.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PersonaDevicePicker: View {
    let devices: [Device]
    @Binding var selection: Device?

    var body: some View {
        HStack {
            Label("Preferred device", systemImage: "iphone")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Menu {
                Picker("Preferred device", selection: $selection) {
                    Text("Unassigned").tag(nil as Device?)
                    ForEach(devices.filter(\.isLive), id: \.persistentModelID) { device in
                        Text(device.name).tag(device as Device?)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(selection?.isLive == true ? selection?.name ?? "Unassigned" : "Unassigned")
                    .lineLimit(1)
            }
            .menuStyle(.button)
            .glassAction()
            .accessibilityLabel("Preferred device")
        }
    }
}

struct PersonalityEditor: View {
    @Binding var category: String
    @Binding var brief: String
    @Binding var narrative: String
    var focusOnAppear = false
    @Environment(DeviceManager.self) private var deviceManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var requestID: UUID?
    @State private var suggestion: PersonalityGenerator.Suggestion?
    @State private var generationError: String?
    @FocusState private var focusedField: Field?

    private enum Field { case category, notes, profile }

    private var usingProfile: Bool { brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var notes: String {
        (usingProfile ? narrative : brief).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canReframe: Bool {
        let provider = deviceManager.visionProvider
        return (provider == .codex || provider == .claude) && deviceManager.isVisionProviderInstalled(provider)
    }

    private var tooLong: Bool { notes.count > PersonalityGenerator.maximumBriefLength || category.count > 120 }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Category").font(.headline)
                input(.category, title: "Persona category", text: $category,
                      placeholder: "e.g. Budget-conscious commuter", lines: 1...1)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Rough notes").font(.headline)
                    Spacer()
                    if !brief.isEmpty {
                        Text("\(brief.count) / \(PersonalityGenerator.maximumBriefLength)")
                            .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    }
                }
                input(.notes, title: "Rough notes", text: $brief,
                      placeholder: "A night-shift nurse in Chicago who bikes to work and prefers practical advice…",
                      lines: 3...7)
                HStack {
                    PlannerMenu()
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .modifier(GlassField(radius: 15))
                    Spacer()
                    if requestID != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { requestID = nil }
                            .glassAction()
                    } else {
                        Button("Reframe", systemImage: "sparkles") {
                            generationError = nil
                            suggestion = nil
                            requestID = UUID()
                        }
                        .glassAction()
                        .disabled(!canReframe || notes.isEmpty || tooLong)
                    }
                }
                .controlSize(.large)
                if tooLong {
                    Text(PersonalityGenerator.GenerationError.invalidBrief.localizedDescription)
                        .foregroundStyle(.orange).font(.caption)
                } else if canReframe {
                    Text("Reframe sends your category and \(usingProfile && !narrative.isEmpty ? "current profile" : "notes") to \(deviceManager.visionProvider.displayName).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Choose Codex or Claude to reframe, or write the profile below.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let generationError {
                    Label(generationError, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.red)
                }
            }

            if let suggestion {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Suggested profile", systemImage: "sparkles").font(.headline)
                        .foregroundStyle(Color.accentColor)
                    Text(suggestion.category).font(.subheadline.bold())
                    Text(suggestion.profile).textSelection(.enabled)
                    if !suggestion.question.isEmpty {
                        Label(suggestion.question, systemImage: "questionmark.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Discard") { self.suggestion = nil }
                            .glassAction()
                        Spacer()
                        Button("Use Profile") {
                            category = suggestion.category
                            narrative = suggestion.profile
                            self.suggestion = nil
                        }
                        .glassAction(primary: true)
                    }
                }
                .padding(14)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Task profile").font(.headline)
                input(.profile, title: "Task profile", text: $narrative,
                      placeholder: "Describe their background, interests, priorities and voice…", lines: 3...12)
                Text("Only the category and profile guide tasks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { if focusOnAppear { focusedField = .category } }
        .task(id: requestID) {
            guard let id = requestID else { return }
            let provider = deviceManager.visionProvider
            let model = deviceManager.visionModel
            do {
                let result = try await PersonalityGenerator.reframe(category: category, notes: notes) { prompt, instructions, schema in
                    switch provider {
                    case .claude:
                        return try await ClaudePhonePlanner.textResponse(prompt: prompt, instructions: instructions, schema: schema, model: model)
                    case .codex:
                        return try await CodexPhonePlanner.textResponse(prompt: prompt, instructions: instructions, schema: schema, model: model)
                    case .uiTars, .onDevice:
                        throw PersonalityGenerator.GenerationError.invalidResponse
                    }
                }
                guard !Task.isCancelled, requestID == id else { return }
                suggestion = result
            } catch {
                guard !Task.isCancelled, requestID == id else { return }
                generationError = error.localizedDescription
            }
            if requestID == id { requestID = nil }
        }
        .onChange(of: [category, brief, narrative, deviceManager.visionProvider.rawValue, deviceManager.visionModel]) { _, _ in
            requestID = nil
            suggestion = nil
            generationError = nil
        }
        .onDisappear { requestID = nil }
    }

    private func input(_ field: Field, title: String, text: Binding<String>,
                       placeholder: String, lines: ClosedRange<Int>) -> some View {
        let radius: CGFloat = field == .category ? 20 : 18
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return TextField(placeholder, text: text, axis: field == .category ? .horizontal : .vertical)
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(lines)
            .focused($focusedField, equals: field)
            .accessibilityLabel(title)
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: field == .category ? 42 : 80, alignment: .leading)
            .modifier(GlassField(radius: radius))
            .overlay {
                shape.strokeBorder(Color.accentColor.opacity(focusedField == field ? 0.85 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .onTapGesture { focusedField = field }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focusedField)
    }
}
