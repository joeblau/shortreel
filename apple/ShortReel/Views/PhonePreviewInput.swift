import AppKit
import SwiftUI

extension PhonePaste {
    @MainActor
    static func fromMac(_ pasteboard: NSPasteboard = .general) throws -> PhonePromptAction {
        .typeText(try validated(pasteboard.string(forType: .string)))
    }
}

/// Keyboard edits stay local until Return. A paste or an Accessibility value
/// assignment already represents a complete line and can go straight through.
struct PhoneTextInput: NSViewRepresentable {
    let name: String
    let enabled: Bool
    @Binding var draft: String
    @Binding var focused: Bool
    let forward: (String) -> Bool

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.cell = Cell(textCell: "")
        field.delegate = field
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderString = "Forward text"
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.input = self
        field.isEnabled = enabled
        field.setAccessibilityLabel("Forward text to \(name)")
        field.setAccessibilityHelp("Paste text directly, or type up to 500 characters and press Return.")
        if field.stringValue != draft { field.replaceDraft(draft) }
    }

    static func dismantleNSView(_ field: Field, coordinator: Void) {
        field.input = nil
        field.abortEditing()
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        var input: PhoneTextInput?

        func replaceDraft(_ text: String) {
            stringValue = text
            currentEditor()?.string = text
        }

        func submit(_ value: String) {
            guard let input, input.enabled, !value.isEmpty, input.forward(value) else { return }
            replaceDraft("")
        }

        func insertAndForward(_ text: String) {
            guard !text.isEmpty else { return }
            guard let editor = currentEditor() else { submit(text); return }
            let result = (editor.string as NSString).replacingCharacters(in: editor.selectedRange, with: text)
            submit(result)
        }

        override func setAccessibilityValue(_ value: Any?) {
            guard let text = value as? String, isEnabled else { return }
            if text.isEmpty {
                replaceDraft("")
                input?.draft = ""
            } else {
                submit(text)
            }
        }

        override func setAccessibilitySelectedText(_ text: String?) {
            if let text, !text.isEmpty { insertAndForward(text) }
            else { super.setAccessibilitySelectedText(text) }
        }

        func controlTextDidBeginEditing(_ notification: Notification) { input?.focused = true }
        func controlTextDidEndEditing(_ notification: Notification) { input?.focused = false }
        func controlTextDidChange(_ notification: Notification) { input?.draft = stringValue }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            submit(textView.string)
            return true
        }
    }

    // The standard field editor is shared between controls. Isolate paste
    // interception and the length limit to this phone's single-line editor.
    private final class Cell: NSTextFieldCell {
        private lazy var editor = Editor.fieldEditor()
        override func fieldEditor(for controlView: NSView) -> NSTextView? {
            editor.field = controlView as? Field
            return editor
        }
    }

    final class Editor: NSTextView {
        weak var field: Field?

        override func paste(_ sender: Any?) {
            if let text = NSPasteboard.general.string(forType: .string) { field?.insertAndForward(text) }
        }

        override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

        override func shouldChangeText(in range: NSRange, replacementString text: String?) -> Bool {
            if let text, let range = Range(range, in: string) {
                guard string.count - string[range].count + text.count <= DevicePromptPlanner.maximumTextLength,
                      !text.contains(where: \.isNewline) else { return false }
            }
            return super.shouldChangeText(in: range, replacementString: text)
        }
    }
}

/// Installed on the fitted image only. AppKit delivers two-finger scrolling
/// separately from a pressed mouse drag, even inside a SwiftUI ScrollView.
struct PhonePreviewInput: NSViewRepresentable {
    let preview: PhoneScreenPreview
    let enabled: Bool
    var pasteFromMac: () -> Void = {}
    var focusChanged: (Bool) -> Void = { _ in }
    let send: (PhonePromptAction, PhoneScreenPreview) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: Void) {
        view.input = nil
    }

    final class Surface: NSView {
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { input?.enabled == true }

        // Never pick a default phone for a window-wide Paste. A click on the
        // actual image gives this one surface the keyboard until focus moves.
        private var selectedForPaste = false
        override var acceptsFirstResponder: Bool { selectedForPaste }

        override func resignFirstResponder() -> Bool {
            selectedForPaste = false
            input?.focusChanged(false)
            return true
        }

        @objc func paste(_ sender: Any?) {
            guard selectedForPaste, window?.firstResponder === self, press == nil else { return }
            input?.pasteFromMac()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard selectedForPaste, window?.firstResponder === self,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v" else {
                return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat { paste(nil) }
            return true
        }

        private var press: (point: CGPoint, size: CGSize, preview: PhoneScreenPreview)?
        private var scroll = PreviewScroll()
        var input: PhonePreviewInput? {
            willSet {
                let changed = input?.preview.sourceID != newValue?.preview.sourceID || input?.imageSize != newValue?.imageSize
                if changed, window?.firstResponder === self { window?.makeFirstResponder(nil) }
                if newValue?.enabled != true || changed {
                    press = nil
                    scroll.cancel()
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            press = nil
            scroll.cancel()
            if window?.firstResponder is Surface, window?.firstResponder !== self {
                window?.makeFirstResponder(nil)
            }
            guard let input, input.enabled else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            selectedForPaste = true
            if window?.makeFirstResponder(self) == true { input.focusChanged(true) }
            else { selectedForPaste = false }
            press = (point, bounds.size, input.preview)
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            guard let press, let input, input.enabled, press.size == bounds.size,
                  let action = PhonePreviewGesture.action(from: press.point,
                    to: convert(event.locationInWindow, from: nil), in: bounds.size, image: input.imageSize)
            else { return }
            // A tap is tied to the button seen at mouse-down. A swipe can span many frames.
            if case .tap = action { input.send(action, press.preview) }
            else { input.send(action, input.preview) }
        }

        override func scrollWheel(with event: NSEvent) {
            guard let input, event.modifierFlags.isDisjoint(with: [.option, .command, .control]) else {
                scroll.cancel()
                super.scrollWheel(with: event)
                return
            }
            let direction = scroll.consume(event)
            guard input.enabled, press == nil else {
                scroll.cancel()
                return
            }
            if let direction {
                input.send(.swipe(direction), input.preview)
            }
        }

        override func swipe(with event: NSEvent) {
            // Discrete AppKit swipes use the opposite sign from scroll deltas.
            guard let input, input.enabled, press == nil, !event.modifierFlags.contains(.option),
                  let direction = PreviewScroll.direction(x: -event.deltaX, y: -event.deltaY, threshold: 1)
            else { return }
            scroll.cancel()
            input.send(.swipe(direction), input.preview)
        }
    }

    private var imageSize: CGSize {
        CGSize(width: preview.cgImage.width, height: preview.cgImage.height)
    }
}

/// Emit one swipe per touch sequence. Wheel mice and synthetic scrolls
/// can omit phases, so group their consecutive ticks into one burst.
private struct PreviewScroll {
    private var travel: CGPoint?
    private var lastTick: TimeInterval?

    mutating func cancel() { travel = nil }

    mutating func consume(_ event: NSEvent) -> PhoneSwipeDirection? {
        guard event.momentumPhase.isEmpty else { return nil }
        let phase = event.phase
        if phase.isEmpty {
            if lastTick.map({ event.timestamp - $0 > 0.2 }) ?? true { travel = .zero }
            lastTick = event.timestamp
        } else {
            lastTick = nil
            if phase.contains(.cancelled) || phase.contains(.ended) {
                cancel()
                return nil
            }
            if phase.contains(.began) { travel = .zero }
        }
        guard var offset = travel else { return nil }
        offset.x += event.scrollingDeltaX
        offset.y += event.scrollingDeltaY
        travel = offset
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
        guard let direction = Self.direction(x: offset.x, y: offset.y, threshold: threshold) else { return nil }
        travel = nil
        return direction
    }

    static func direction(x: CGFloat, y: CGFloat, threshold: CGFloat) -> PhoneSwipeDirection? {
        guard max(abs(x), abs(y)) >= threshold else { return nil }
        if abs(y) >= abs(x) { return y < 0 ? .up : .down }
        return x < 0 ? .left : .right
    }
}
