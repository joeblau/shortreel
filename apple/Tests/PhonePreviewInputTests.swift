import AppKit
import SwiftUI

@main @MainActor
enum PhonePreviewInputTests {
    static func preview(_ source: String = "one", gray: CGFloat = 0, width: Int = 100) -> PhoneScreenPreview {
        let context = CGContext(data: nil, width: width, height: 200, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 200))
        return PhoneScreenPreview(capturedAt: Date(), cgImage: context.makeImage()!, sourceID: source)
    }

    static func scroll(x: Int32 = 0, y: Int32 = 0, phase: CGScrollPhase? = nil, momentum: Bool = false,
                       unit: CGScrollEventUnit = .pixel, at ms: UInt64 = 1000) -> NSEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!
        event.timestamp = ms * 1_000_000
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum ? 2 : 0)
        return NSEvent(cgEvent: event)!
    }

    static func main() throws {
        _ = NSApplication.shared
        let size = CGRect(x: 0, y: 0, width: 100, height: 200)
        let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: false)
        let view = PhonePreviewInput.Surface(frame: size)
        window.contentView = view
        // NSWindow drops mouse events until it is ordered. Keep the fixture offscreen.
        window.setFrameOrigin(NSPoint(x: -8000, y: -8000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        var actions: [PhonePromptAction] = []
        var frames: [UUID] = []
        func display(_ frame: PhoneScreenPreview, enabled: Bool = true) {
            view.input = PhonePreviewInput(preview: frame, enabled: enabled) { action, preview in
                actions.append(action)
                frames.append(preview.id)
            }
        }
        func mouse(_ type: NSEvent.EventType, _ y: CGFloat) {
            let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: 50, y: 200 - y), modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }

        let first = preview(), next = preview(gray: 1)
        display(first)
        precondition(view.acceptsFirstMouse(for: nil))
        mouse(.leftMouseDown, 150)
        mouse(.leftMouseDragged, 110)
        display(next)
        mouse(.leftMouseUp, 50)
        let drag = PhonePromptAction.drag(0.5, 0.75, 0.5, 0.25)
        precondition(actions == [drag] && frames == [next.id])
        precondition(PhonePreviewGesture.targetMatches(first.cgImage, next.cgImage, drag))
        precondition(!PhoneScreenComparison.targetMatches(first.cgImage, next.cgImage, drag))
        precondition(!PhonePreviewGesture.targetMatches(first.cgImage, preview(width: 120).cgImage, drag))
        mouse(.leftMouseDown, 50)
        display(first)
        mouse(.leftMouseUp, 50)
        precondition(actions.last == .tap(0.5, 0.25) && frames.last == next.id)
        precondition(!PhonePreviewGesture.targetMatches(next.cgImage, first.cgImage, .tap(0.5, 0.25)))
        for other in [preview("two"), preview(width: 120)] {
            mouse(.leftMouseDown, 150)
            display(other)
            mouse(.leftMouseUp, 50)
            display(first)
        }
        mouse(.leftMouseDown, 150)
        display(first, enabled: false)
        precondition(!view.acceptsFirstMouse(for: nil))
        view.scrollWheel(with: scroll(y: -30, phase: .began))
        display(first)
        mouse(.leftMouseUp, 50)
        view.scrollWheel(with: scroll(y: -30, phase: .changed))
        precondition(actions.count == 2)

        actions.removeAll()
        view.scrollWheel(with: scroll(y: -5, phase: .began))
        display(next)
        view.scrollWheel(with: scroll(x: 2, y: -8, phase: .changed))
        view.scrollWheel(with: scroll(y: -80, phase: .changed))
        view.scrollWheel(with: scroll(phase: .ended))
        view.scrollWheel(with: scroll(y: -70, momentum: true))
        precondition(actions == [.swipe(.up)] && frames.last == next.id)
        view.scrollWheel(with: scroll(y: 3, phase: .began))
        view.scrollWheel(with: scroll(phase: .cancelled))
        view.scrollWheel(with: scroll(y: 30, phase: .changed))
        view.scrollWheel(with: scroll(x: -20, y: 5, phase: .began))
        view.scrollWheel(with: scroll(x: 25, phase: .began))
        view.scrollWheel(with: scroll(y: 1, unit: .line))
        view.scrollWheel(with: scroll(y: 1, unit: .line, at: 1060))
        view.scrollWheel(with: scroll(y: -100, at: 1500))
        precondition(actions == [.swipe(.up), .swipe(.left), .swipe(.right), .swipe(.down), .swipe(.up)])
        display(next, enabled: false)
        view.scrollWheel(with: scroll(y: -100, at: 1750))
        display(next)
        view.scrollWheel(with: scroll(y: -100, at: 1810))
        precondition(actions.count == 5)
        try pasteRouting(window: window)
        forwardingField(window: window)
        print("Preview gestures, paste routing, single-line forwarding and text limits passed")
    }

    static func forwardingField(window: NSWindow) {
        var sent: [String] = []
        let input = PhoneTextInput(name: "Test phone", enabled: true, draft: .constant(""), focused: .constant(false)) {
            guard let literal = try? PhonePaste.validated($0) else { return false }
            sent.append(literal)
            return true
        }
        let host = NSHostingView(rootView: input.frame(width: 200, height: 36))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ node: NSView) -> PhoneTextInput.Field? {
            if let field = node as? PhoneTextInput.Field { return field }
            return node.subviews.compactMap(find).first
        }
        guard let field = find(host) else { preconditionFailure("Missing text field") }
        precondition(field.usesSingleLineMode && field.accessibilityLabel() == "Forward text to Test phone")
        precondition(!field.isBordered && field.focusRingType == .none)
        precondition(window.makeFirstResponder(field))
        guard let editor = field.currentEditor() as? PhoneTextInput.Editor else { preconditionFailure("Missing field editor") }
        let line = String(repeating: "a", count: 500)
        editor.insertText(line, replacementRange: NSRange(location: 0, length: 0))
        editor.insertText("x", replacementRange: NSRange(location: 500, length: 0))
        precondition(editor.string == line && sent.isEmpty)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        precondition(sent == [line] && editor.string.isEmpty)
        field.setAccessibilityValue(line + "x")
        field.setAccessibilityValue("never\nsubmit")
        field.setAccessibilityValue("")
        precondition(sent == [line])
        field.setAccessibilityValue("  Direct value  ")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        precondition(sent == [line, "  Direct value  "])
        editor.insertText("draft", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 1, length: 3))
        field.insertAndForward("one")
        precondition(sent.last == "donet" && editor.string.isEmpty)
        editor.insertText("unsent", replacementRange: NSRange(location: 0, length: 0))
        window.makeFirstResponder(nil)
        precondition(sent.count == 3)
        field.isEnabled = false
        field.setAccessibilityValue("disabled")
        precondition(sent.count == 3)
    }

    static func pasteRouting(window: NSWindow) throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        for value in [nil, "", "  ", "ok\nsend", "hello\r\n", "a\tb", "caf\u{e9}", "🙂",
                      String(repeating: "x", count: 501)] as [String?] {
            clipboard.clearContents()
            if let value { clipboard.setString(value, forType: .string) }
            do {
                _ = try PhonePaste.fromMac(clipboard)
                preconditionFailure("Invalid clipboard content reached input")
            } catch is PhonePaste.Failure {}
        }
        let literal = #"  Joe's "notes" & https://example.com/?q=%s+more  "#
        clipboard.clearContents()
        clipboard.setString(literal, forType: .string)
        let content = NSView(frame: window.contentView!.bounds)
        window.contentView = content
        var sent: [String] = []
        var highlightedPhones: Set<String> = []
        func surface(_ source: String, x: CGFloat) -> PhonePreviewInput.Surface {
            let view = PhonePreviewInput.Surface(frame: CGRect(x: x, y: 0, width: 50, height: 100))
            content.addSubview(view)
            view.input = PhonePreviewInput(preview: preview(source), enabled: true, pasteFromMac: {
                let action = try? PhonePaste.fromMac(clipboard)
                precondition(action == .typeText(literal))
                sent.append(source)
            }, focusChanged: { focused in
                if focused { highlightedPhones.insert(source) }
                else { highlightedPhones.remove(source) }
            }, send: { _, _ in })
            return view
        }
        let first = surface("one", x: 0)
        let second = surface("two", x: 50)
        func focus(_ x: CGFloat) {
            for eventType in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(with: eventType, location: CGPoint(x: x, y: 50), modifierFlags: [],
                    timestamp: 2, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!)
            }
        }
        func paste(repeated: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 3,
                windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                isARepeat: repeated, keyCode: 9)!
            _ = window.performKeyEquivalent(with: event)
        }
        paste()
        precondition(sent.isEmpty)
        focus(25)
        precondition(window.firstResponder === first)
        precondition(highlightedPhones == ["one"] && (first.layer?.borderWidth ?? 0) == 0)
        paste()
        paste(repeated: true)
        focus(75)
        precondition(window.firstResponder === second)
        precondition(highlightedPhones == ["two"] && (second.layer?.borderWidth ?? 0) == 0)
        first.paste(nil)
        paste()
        precondition(sent == ["one", "two"])
        second.input = nil
        precondition(highlightedPhones.isEmpty)
        paste()
        precondition(sent.count == 2 && clipboard.string(forType: .string) == literal)
    }
}
