# Controlling phones in ShortReel

Connect each phone to the Mac with a USB data cable. Unplugging a phone removes its card after the next USB scan. Reconnecting restores its card and, for a paired iPhone, reconnects Bluetooth control. The Devices window shows each preview, its connection status and a Home button beside the device icon. Use the **+** menu in the toolbar for iPhone or Android setup. Each card’s **…** menu includes **Refresh Screen**.

- **iPhone** — Unlock the phone, trust this Mac and choose **+ → Connect iPhone** in ShortReel. Pair this Mac under **Settings → Accessibility → Touch → AssistiveTouch → Devices** on the iPhone. USB supplies the picture and Bluetooth carries input. In the connection window, use **USB screen** to allow screen access or select the matching source.
- **Android** — Enable USB debugging in Developer options and approve this Mac on the phone. ShortReel discovers USB devices using an existing Android SDK Platform Tools installation. It takes repeated screenshots for the preview. Frame rate depends on device resolution and USB capture speed.

Drag a device name onto another card to rearrange the gallery. ShortReel remembers the order on this Mac, including when a phone is unplugged and reconnected.

Click in a preview to tap or click and drag inside the image to swipe. Two-finger scrolling and the scroll wheel over a phone send one swipe per gesture. Scroll down to swipe up to the next video. Hold Option while scrolling to move the gallery instead. Click the device’s Home button to return to its Home Screen.

Each live, controllable screen offers **Swipe up**, **Swipe down**, **Swipe left**, and **Swipe right** accessibility actions. In Skydive, try “Swipe up on the SR2 screen” or “Click Home on SR2.” Use the device name and check the updated preview before the next action.

## Pasting text

Select a text field on the phone, then use **Forward text** directly below its preview. Pasting into the bar forwards the line immediately. For manual entry, type a line and press Return or click the arrow. Return stays on the Mac. The bar clears once ShortReel accepts the input. Each phone has a separate bar and draft.

Skydive can set the accessibility value of **Forward text to SR2** directly. Setting a complete value forwards it once. For example, “Tap the search box on SR2 and put ‘pencil drawing’ into Forward text to SR2.” The same 500-character limit applies to the bar and Mac clipboard.

Copy text on the Mac, then click a text field inside the phone preview. The phone icon beside the device name changes color to show where **⌘V** will paste. Once the field is active, press **⌘V** or choose **… → Paste from Mac** on that card. In Skydive, try “Click the search field on SR2, use Paste from Mac on the SR2 screen, and check the text.” Both paste commands are also accessibility actions on each available screen.

**Paste from Mac** reads the clipboard once on request and enters the text through Bluetooth on iPhone or USB on Android. It supports one line of up to 500 US keyboard characters. ShortReel rejects unsupported text before typing and never adds a Return keystroke. Wait for **Pasting…** to finish and check the field before submitting.

**Paste from Device** sends the phone’s native Paste command. Use it for emoji, accented characters or multiple lines when the text is already on that phone’s clipboard. It does not transfer the Mac clipboard.
