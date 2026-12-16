# ShortReel

View and control multiple iPhones and Android devices from one Mac. Drag a device header to reorder the gallery. Click its screen to tap, drag to swipe, or use the Home button on its card. Each phone exposes its own actions to macOS Accessibility.

## Install

ShortReel requires an Apple silicon Mac running macOS 15 or later. Install the [Homebrew cask](https://github.com/joeblau/homebrew-hb) with

```sh
brew install --cask joeblau/hb/shortreel
```

To update, run `brew upgrade --cask joeblau/hb/shortreel`. You can also download the signed ZIP from [GitHub Releases](https://github.com/joeblau/shortreel/releases/latest) and move ShortReel to Applications.

## Connect a phone

- **iPhone** — Unlock the phone, connect a USB data cable and trust the Mac. Click the info button in ShortReel for AssistiveTouch and Bluetooth pairing. Allow Bluetooth for controls and Camera for the USB preview when prompted. macOS may also request Microphone access for the capture device. Keep the USB cable connected. If a preview stops while the phone is locked, unlock it and click Refresh Devices.
- **Android** — Install Android Platform Tools with `brew install --cask android-platform-tools` or use your Android SDK. Enable USB debugging on the phone and approve the connected Mac.

Click an editable field on the phone, then paste into **Forward text** below that device. You can also type a line there and press Return. See [phone controls](apple/PhoneControl.md) for gestures, keyboard shortcuts, and accessibility actions.

ShortReel's iPhone integration uses undocumented macOS interfaces. Compatibility may change with macOS releases.

## Development

Open `apple/ShortReel.xcodeproj` in Xcode and select the macOS ShortReel scheme. Run `apple/Tests/run-release.sh` for the device transport, screen, gesture and clipboard checks. See [publishing releases](apple/Release.md) for signing and distribution.
