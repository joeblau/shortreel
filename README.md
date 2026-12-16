<p align="center">
  <img src="docs/images/shortreel-icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">ShortReel</h1>

<p align="center">View and control iPhones and Android phones side by side on your Mac.</p>

## Install with Homebrew

Requires an **Apple silicon Mac running macOS 15 or later**. Install the [Homebrew](https://brew.sh/) cask, then open ShortReel from Applications.

```sh
brew install --cask joeblau/hb/shortreel
```

- **First install** — If Homebrew reports an untrusted tap, review the [cask](https://github.com/joeblau/homebrew-hb/blob/main/Casks/shortreel.rb), run `brew trust --cask joeblau/hb/shortreel`, and retry.
- **Update** — Run `brew upgrade --cask joeblau/hb/shortreel`.
- **Manual install** — [Download the signed ZIP](https://github.com/joeblau/shortreel/releases/latest), unzip it, and drag ShortReel to Applications.

![ShortReel showing sample screens from two iPhones and one Android phone, each with a Home button and a Forward text field](docs/images/shortreel.png)

## Connect a phone

### iPhone

USB shows the screen. Bluetooth sends input through AssistiveTouch. Keep the cable connected.

1. Unlock your iPhone, connect it to the Mac with a USB data cable, and tap **Trust** if prompted.
2. On the iPhone, open **Settings → Accessibility → Touch → AssistiveTouch** and turn it on.
3. In ShortReel, choose **+ → Connect iPhone**, select the phone, and click **Enable Control**.
4. On the iPhone’s AssistiveTouch page, open **Devices → Bluetooth Devices** and select your Mac. Click **Home** on the phone’s card to test the connection.

Click **ⓘ** in ShortReel for the setup guide. Allow Bluetooth for control and Camera for the USB preview. macOS may also request Microphone access.

If the preview is blank, unlock the phone and choose **+ → Connect iPhone → USB screen → Allow screen access and refresh**.

### Android

Android uses USB for both the preview and controls. Install Android SDK Platform Tools if needed.

```sh
brew install --cask android-platform-tools
```

Turn on **Developer options → USB debugging**, connect the phone with a USB data cable, and approve the Mac on the phone. The phone appears automatically.

## Control a phone

| Action | How |
| --- | --- |
| Tap or swipe | Click or drag inside a phone’s preview. Scroll down to swipe up. |
| Go Home | Click the house above that phone’s screen. |
| Send text | Select a field on the phone. Paste into **Forward text** to send immediately, or type and press **Return**. |
| Reorder phones | Drag a device name onto another card. ShortReel remembers the order. |

Each phone has its own macOS Accessibility actions. See [Phone controls](apple/PhoneControl.md) for Skydive examples, clipboard limits, and keyboard shortcuts.

## Development

Open [ShortReel.xcodeproj](apple/ShortReel.xcodeproj) in Xcode and select the **ShortReel** macOS scheme. Run `apple/Tests/run-release.sh` for the release checks. See [Publishing ShortReel](apple/Release.md) for signing and distribution.

The iPhone integration uses undocumented macOS interfaces. Compatibility may change with macOS updates.
