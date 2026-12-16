import Foundation
import ImageIO

@main
struct AndroidUSBTests {
    static func main() async throws {
        let listing = """
        List of devices attached
        first device usb:1-1 model:Pixel_8 transport_id:4
        second unauthorized usb:1-2 transport_id:8
        third device model:Pixel_9 transport_id:9
        localhost:5555 device model:Wireless transport_id:14
        """
        let devices = AndroidUSBDevice.parse(listing)
        precondition(devices.map(\.id) == ["first", "second"])
        precondition(devices.first?.name == "Pixel 8")
        precondition(devices.last?.state == "unauthorized")
        precondition(AndroidADB.input(.home, width: 100, height: 200) == ["keyevent", "KEYCODE_HOME"])
        precondition(AndroidADB.input(.press(.paste), width: 100, height: 200) == ["keyevent", "KEYCODE_PASTE"])
        precondition(AndroidADB.input(.tap(1, 1), width: 100, height: 200) == ["tap", "99", "199"])
        precondition(AndroidADB.input(.tap(-0.2, 1), width: 100, height: 200) == nil)
        precondition(AndroidADB.input(.drag(0.5, 1, 0.5, 0),
                                      width: 101, height: 201) == ["swipe", "50", "200", "50", "0", "300"])
        for (direction, coordinates) in [(PhoneSwipeDirection.up, ["50", "150", "50", "50"]),
                                        (.down, ["50", "50", "50", "150"]),
                                        (.left, ["75", "100", "25", "100"]),
                                        (.right, ["25", "100", "75", "100"])] {
            precondition(AndroidADB.input(.swipe(direction), width: 101, height: 201) == ["swipe"] + coordinates + ["300"])
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = folder.appendingPathComponent("adb")
        let script = """
        #!/bin/sh
        case "$*" in
          "devices -l") cat <<'LIST'
        \(listing)
        LIST
        ;;
          "-t 9 get-devpath") echo usb:1-3 ;;
          "-t 14 get-devpath") echo unknown ;;
          "-t 9 exec-out screencap -p") cat "$0.png" ;;
          "-t 9 shell -T "*)
            test "$#" -eq 5 || exit 2
            PATH="$(dirname "$0"):$PATH" /bin/sh -c "$5"
            ;;
          *"shell input"*) echo "$*" >> "$0.inputs" ;;
          *) exit 1 ;;
        esac
        """
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let input = folder.appendingPathComponent("input")
        try """
        #!/bin/sh
        test "$1" = "text" && test "$#" -eq 2 || exit 2
        printf '%s' "$2" | sed 's/%s/ /g' >> "$0.received"
        """.write(to: input, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: input.path)
        let discovered = try await AndroidADB.devices(fake)
        precondition(discovered.map(\.transport) == ["4", "8", "9"])
        try await swipeOnSelectedTransport(fake)
        print("Android USB discovery, routing, input geometry, swipe and literal paste passed")
    }

    @MainActor
    static func swipeOnSelectedTransport(_ adb: URL) async throws {
        let image = CGContext(data: nil, width: 101, height: 201, bitsPerComponent: 8, bytesPerRow: 101,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        let png = CGImageDestinationCreateWithURL(adb.appendingPathExtension("png") as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, image, nil)
        precondition(CGImageDestinationFinalize(png))
        let screen = AndroidScreen()
        let observation = Task { await screen.observe(adb, transport: "9") }
        defer { observation.cancel() }
        func waitUntilReady() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !screen.canSend && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            precondition(screen.canSend)
        }
        try await waitUntilReady()
        let frame = screen.frame!
        screen.send(.swipe(.up), executable: adb, transport: "4", displayed: frame)
        screen.send(.swipe(.up), executable: adb, transport: "9",
                    displayed: .init(capturedAt: .distantPast, cgImage: image, sourceID: "9"))
        precondition(screen.canSend)
        screen.send(.swipe(.up), executable: adb, transport: "9", displayed: frame)
        precondition(!screen.canSend)
        screen.send(.swipe(.up), executable: adb, transport: "9", displayed: frame)
        try await waitUntilReady()
        screen.send(.swipe(.up), executable: adb, transport: "9", displayed: frame)
        precondition(screen.canSend)
        let sent = try String(contentsOf: adb.appendingPathExtension("inputs"), encoding: .utf8)
        precondition(sent == "-t 9 shell input swipe 50 150 50 50 300\n")

        let literal = #"  Joe's "notes" $HOME $(echo test) ; & <> | \ %s %s?key=value  "#
        screen.send(.typeText(literal), executable: adb, transport: "4", displayed: screen.frame!)
        precondition(screen.canSend)
        screen.send(.typeText(literal), executable: adb, transport: "9", displayed: screen.frame!)
        precondition(!screen.canSend)
        try await waitUntilReady()
        let result = adb.deletingLastPathComponent().appendingPathComponent("input.received")
        let received = try String(contentsOf: result, encoding: .utf8)
        precondition(received == literal && screen.inputError == nil)
        do {
            try await AndroidADB.sendText("submit\n", executable: adb, transport: "9")
            preconditionFailure("Paste sent an Enter key")
        } catch is PhonePaste.Failure {}
    }
}
