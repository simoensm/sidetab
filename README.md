<p align="center">
  <img src="Tools/icon-1024.png" width="160" alt="SideTab icon">
</p>

<h1 align="center">SideTab</h1>

<p align="center">
  Use an Android tablet as a second display for your Mac, over a USB-C cable.<br>
  Free and open source. Up to 120 Hz with the SideTab tablet app, which SideTab installs for you.
</p>

---

Apple's Sidecar only works with iPads, and Samsung's Second Screen only works with Windows. SideTab fills the gap: plug your Galaxy Tab (or any Android tablet) into your Mac and it shows up as a real extended display. Drag windows onto it, arrange it in System Settings, unplug it and everything moves back.

## Features

- **A real extended display.** macOS sees it as a monitor, so it works with every app, Mission Control and Displays settings.
- **Plug and play.** SideTab lives in the menu bar. Plug the tablet in and the display appears; unplug it and it goes away.
- **Sharp.** Retina (2x) rendering, encoded with the Mac's hardware H.264 encoder.
- **Native refresh rate.** The SideTab tablet app decodes straight to the screen at the tablet's full refresh rate (120 Hz on a Galaxy Tab S9). SideTab installs it on the tablet over the cable; without it, the tablet's browser is used, which is limited to 60 Hz.
- **Your choice of size.** *Same as Mac* matches your Mac's screen so windows and text look the same on both; *Larger Text*, *Default* and *More Space* fit the tablet exactly.
- **Touch and S Pen, like Sidecar.** The pen points and clicks (hover moves the pointer, the side button right-clicks); fingers tap to click and scroll with two fingers. Palm rejection ignores your hand while the pen is near the screen.
- **Charges your tablet.** Galaxy tablets often power the Mac over USB-C instead of the other way round; SideTab switches the port so the tablet always takes power from the Mac and never drains its battery into it, and shows the battery in the menu.
- **Wired and private.** Everything goes through the USB cable. SideTab only listens on your Mac's loopback interface, never on your network.

## Requirements

| | |
|---|---|
| **Mac** | macOS 13 Ventura or later, Apple silicon or Intel |
| **Tools** | Xcode or the Command Line Tools: `xcode-select --install` |
| **Android Studio** | Optional, to build the 120 Hz tablet app. Without it the tablet uses its browser (60 Hz). |
| **adb** | `brew install android-platform-tools` |
| **Tablet** | Android with Chrome (or Samsung Internet), and [USB debugging](https://developer.android.com/studio/debug/dev-options) switched on |
| **Cable** | A USB-C cable that carries data, not just power |

Tested on a MacBook Pro (M4) with a Samsung Galaxy Tab S9.

## Install

```bash
git clone https://github.com/simoensm/sidetab.git
cd sidetab
bash build.sh install
```

This builds `SideTab.app` (and, if Android Studio is installed, the tablet app inside it), copies it to Applications and opens it. Its icon appears in the menu bar. The first build of the tablet app downloads Android's build tools and takes a few minutes.

The first time:

1. **Signing certificate.** The build creates a local code-signing certificate called "SideTab Local Signing" in your login keychain, so macOS keeps SideTab's permissions across rebuilds. macOS may ask for your password and whether `codesign` can use the key: choose **Always Allow**.
2. **Screen recording.** macOS asks to let SideTab record the screen (it needs this to send the display's picture to the tablet). Allow it in System Settings > Privacy & Security > Screen & System Audio Recording, then click **Relaunch** in SideTab's menu.
3. **Accessibility** (for touch). macOS asks to let SideTab control the pointer. Allow it in System Settings > Privacy & Security > Accessibility.
4. **USB debugging.** Plug in the tablet and tap **Allow** on the "Allow USB debugging?" prompt.
5. **On the tablet** SideTab installs and opens the SideTab app, which goes full screen by itself. (Without the app, the viewer opens in the browser: tap **Use as Display**.)

Then place the new "SideTab" display in System Settings > Displays.

## Using it

Click the icon in the menu bar:

- **Switch** – on means "become a display whenever the tablet is plugged in".
- **Resolution** – *Same as Mac*, *Larger Text*, *Default* or *More Space*.
- **Video** – frame rate (30 / 60 / 120) and quality (Balanced / High / Maximum). 120 fps needs the tablet app; the browser viewer is capped at 60.
- **Touch Input** – use the touchscreen and S Pen to control the Mac (on by default).
  - **Fingers**: tap to click, double-tap to double-click, long press or two-finger tap to right-click, two fingers to scroll (with momentum). Sliding one finger does nothing.
  - **S Pen**: hover moves the pointer, tap clicks, press and move drags, hold the side button and tap to right-click.
- **Match Mac Brightness** – the tablet follows your Mac's screen brightness; turning it off gives the tablet back its own brightness and auto-brightness.
- **Open on Tablet** – reopens the viewer if you closed it.
- **Open at Login** – start SideTab with your Mac.

To leave full screen on the tablet, swipe from the edge of the screen.

## Troubleshooting

SideTab writes a log to `~/Library/Logs/SideTab.log`; compiler output goes to `build.log`.

| Symptom | Fix |
|---|---|
| "Needs permission to record the screen" | Allow SideTab in Screen & System Audio Recording, then click **Relaunch**. If it's already on, remove it with **–**, add it again and relaunch. |
| "Unlock your tablet and allow USB debugging" | Accept the prompt on the tablet. |
| "Android platform tools aren't installed" | `brew install android-platform-tools` |
| "Port 8080 is in use" | Another copy of SideTab is running. |
| Tablet says it can't play the picture | Pick *Default* or *Larger Text*. |
| Picture feels choppy | Keep the frame rate at 60 and set the tablet's Motion smoothness to Adaptive. Add `#stats` to the address on the tablet (`http://localhost:8080/#stats`) for a live readout. |
| Tablet battery drains while plugged in | SideTab checks every 10 seconds that the tablet takes power from the Mac and switches its USB port if it doesn't. Check `~/Library/Logs/SideTab.log` for lines starting with "Power:". |
| Touch does nothing | Turn on **Touch Input**, and allow SideTab in Privacy & Security > Accessibility. |
| Thin black bars | *Same as Mac* keeps your Mac's shape; the other sizes fill the tablet exactly. |

## How it works

```
CGVirtualDisplay → ScreenCaptureKit → VideoToolbox (H.264) → WebSocket → adb reverse → browser on the tablet (WebCodecs)
```

1. SideTab creates a virtual display. macOS treats it like a monitor you plugged in.
2. ScreenCaptureKit captures it and VideoToolbox encodes it in hardware with low-latency settings.
3. A small server on the Mac's loopback interface serves the viewer page and streams frames over a WebSocket.
4. `adb reverse` makes those ports reachable from the tablet as `localhost`, through the cable.
5. The SideTab tablet app (`android/`) decodes the video with Android's low-latency hardware decoder straight onto a surface locked to the screen's full refresh rate. Without the app, the tablet's browser decodes it (WebCodecs) on a background thread.

| File | Role |
|---|---|
| `Sources/SideTabApp.swift`, `MenuView.swift` | Menu bar app and its panel |
| `Sources/AppModel.swift` | When to add or remove the display; settings |
| `Sources/Resolution.swift` | Resolution, frame rate and quality options |
| `Sources/Session.swift` | One run: display, capture, encoding |
| `Sources/VirtualDisplay.swift`, `CGVirtualDisplay.h` | The virtual display |
| `Sources/ScreenCapturer.swift`, `H264Encoder.swift` | Capture and hardware encoding |
| `Sources/StreamServer.swift`, `AndroidLink.swift` | Viewer page, video socket, USB link and charging |
| `Sources/InputInjector.swift` | Touch and pen input as mouse events |
| `android/` | The tablet app (Java, no libraries): decoding, touch and S Pen |
| `web/index.html` | The browser viewer, used when the tablet app isn't installed |
| `Tools/` | App icon and signing helpers |

## Limitations

- **Private API.** The virtual display uses `CGVirtualDisplay`, a private CoreGraphics API (the same one BetterDisplay and DeskPad rely on). A macOS update could break it.
- **No pinch-to-zoom.** macOS doesn't let apps simulate trackpad gestures smoothly; pen pressure isn't passed through either.
- **Build from source.** There's no prebuilt, notarized download; you compile it on your own Mac (it takes about a minute).
- **One tablet at a time.**

## Roadmap

- Pen pressure
- Prebuilt, notarized releases

Contributions and bug reports are welcome. Please include `~/Library/Logs/SideTab.log` with any issue.

## License

[MIT](LICENSE) © 2026 Mathias Simoens

SideTab is an independent project and is not affiliated with Apple or Samsung. Mac, macOS and Sidecar are trademarks of Apple Inc.; Galaxy is a trademark of Samsung Electronics.
