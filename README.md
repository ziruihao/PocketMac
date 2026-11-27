# PocketMac

Stream your Mac desktop to a foldable iPhone held half-folded like a mini laptop: the top half shows the screen, the bottom half has a keyboard and trackpad.

This is the **first prototype**. It streams over a direct UDP connection to an address you type in. CloudKit pairing, ICE/STUN, the TURN relay, encryption and the virtual display described in the PRD are not built yet (see [Not in this prototype](#not-in-this-prototype)).

## Repository layout

```
project.yml                     XcodeGen spec for both apps (generates PocketMac.xcodeproj)
Packages/PocketMacKit/          Shared Swift package
  Sources/PocketMacProtocol/    Wire protocol, framing, reliable input, HEVC helpers, keyboard layout (platform-neutral, unit-tested)
  Sources/PocketMacTransport/   Network.framework UDP channel + listener (Apple platforms only)
  Tests/PocketMacProtocolTests/ 40 XCTest cases
Host/                           macOS menu-bar app (ScreenCaptureKit -> VideoToolbox HEVC -> UDP; CGEvent input injection)
Client/                         iOS app (UDP -> HEVC decode/render; laptop mode in portrait, full-screen trackpad in landscape)
.github/workflows/ci.yml        Linux package tests + macOS runner that builds both apps unsigned
```

## Requirements

- A Mac on **macOS 14 Sonoma or later** with **Xcode 16 or later**.
- An iPhone on **iOS 17 or later** (built for the iPhone Duo, works on any iPhone).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- Your Apple Developer account signed in to Xcode (Settings > Accounts).

## Build and run

```bash
git clone git@github.com:ziruihao/PocketMac.git
cd PocketMac
xcodegen generate          # creates PocketMac.xcodeproj (git-ignored; rerun after editing project.yml or adding files)
open PocketMac.xcodeproj
```

In Xcode, for **each** of the two targets (`PocketMacHost`, `PocketMacClient`), open **Signing & Capabilities** and pick your team. To avoid doing this after every regeneration, set `DEVELOPMENT_TEAM` in `project.yml` to your team ID instead. If the bundle IDs `com.ziruihao.PocketMac.host` / `.client` are taken in your account, change `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`.

### Mac host

1. Select the **PocketMacHost** scheme and **My Mac**, then Run (⌘R). The app has no Dock icon; it shows a laptop icon in the menu bar.
2. Click the icon and grant both permissions:
   - **Screen Recording**: click *Grant…*, enable PocketMac in System Settings > Privacy & Security > Screen & System Audio Recording, then **quit and relaunch** the app (macOS only applies this grant at launch).
   - **Accessibility**: click *Grant…* and enable PocketMac in System Settings > Privacy & Security > Accessibility. Without it macOS silently drops injected mouse and keyboard events.
3. The menu shows "Listening on UDP 50750" plus the Mac's IP addresses. If the macOS firewall asks about incoming connections, allow them.

Debug builds are re-signed on each build, and macOS can treat each build as a new app. If permissions seem granted but stop working after a rebuild, remove PocketMac from both lists in System Settings and grant again. Running from a stable location (Product > Archive, or copying the built `.app` to `/Applications`) avoids this.

### iPhone client

1. Plug in the iPhone (or pair it wirelessly), enable Developer Mode on it (Settings > Privacy & Security > Developer Mode), select the **PocketMacClient** scheme and the phone, then Run.
2. Allow **Local Network** access when iOS asks; without it the app cannot reach the Mac over Wi-Fi.
3. Enter one of the addresses shown in the Mac's menu and tap **Connect**.

Usage:

- **Portrait (laptop mode)**: the top half is the desktop and the bottom half is the keyboard plus trackpad.
- **Landscape**: the full-screen desktop, and the whole screen acts as a trackpad.
- **Trackpad**: one finger moves the pointer, tap to click, tap twice quickly to double-click, two-finger tap to right-click, two-finger drag to scroll, and press-and-hold then drag to click-drag.
- **Keyboard**: each key registers on first contact, and several fingers can be down at once. Character keys show an iOS-style popup preview; other keys highlight and shrink slightly. Every press gives a light haptic. Modifier keys latch. Tap ⌘ then C to send ⌘C; the modifier releases after the next key. Tap a latched modifier again to cancel it. Caps lock toggles. The key codes assume a US (ANSI) keyboard layout on the Mac.
- **Stats and Disconnect**: the ⋯ button in the corner of the desktop shows fps, bitrate, RTT and lost frames, and has a Disconnect button.

### Networking notes

- The Mac listens on **UDP port 50750** (you can change it in the menu); the phone connects to it.
- Same Wi-Fi network: works directly.
- Different networks: only works if the phone can reach the Mac's address directly over UDP, for example with Tailscale on both devices (use the Mac's `100.x` address) or a router port forward. NAT traversal is planned through ICE and TURN; it is not in this prototype.
- Traffic is **not encrypted** in this prototype. Use it only on networks you trust, or over Tailscale or WireGuard.

### Running the tests

```bash
cd Packages/PocketMacKit
swift test          # works on macOS and on Linux (Swift 5.9+)
```

## Architecture

```
Mac host                                                   iPhone client
SCStream (NV12, <=60 fps, cursor) -> VTCompressionSession  UDP -> FrameReassembler -> AVSampleBufferDisplayLayer
 HEVC Main, real-time, no B-frames,   -> VideoFragmenter   (hardware HEVC decode, frames displayed immediately)
 low-latency rate control when available -> UDP datagrams  Keyboard / Trackpad -> InputEvent -> reliable or unreliable UDP
CGEvent injection <- OrderedReliableReceiver <- UDP
```

The wire protocol (`PocketMacProtocol`) uses one UDP association with big-endian binary messages. Each message starts with a 4-byte header: the magic `PM`, a version byte and a type byte.

- **Handshake**: the client sends `hello` (its screen size and device name) every 500 ms until the host replies with `helloAck`, which carries the stream size. A new `hello` from a different address takes over the session.
- **Video**: each encoded frame is a 4-byte length-prefixed HEVC access unit. Keyframes carry VPS, SPS and PPS in front of the slices, so the client can rebuild its decoder from any keyframe. Frames are split into fragments of at most 1,200 bytes, which stays under the IPv6 minimum MTU. Frame IDs are contiguous, so any gap means loss. After a loss the client drops delta frames and sends `keyframeRequest` (throttled to one every 200 ms). The host then re-encodes the last captured frame as a keyframe. That re-encode matters because ScreenCaptureKit sends no new frames while the screen is static. Incomplete frames time out after 150 ms for the same reason.
- **Input**: pointer moves and scrolls are sent once (fire-and-forget). Clicks, keys and text go through a small reliable, ordered channel: sequence numbers, a cumulative `inputAck` from the host, and retransmission every 40 ms. The host holds back anything that arrives after a gap, so a key-up can never overtake its key-down and leave a key stuck.
- **Adaptive bitrate**: the client sends a `report` every second (frames received, frames dropped, RTT). The host adjusts with AIMD: it multiplies the bitrate by 0.75 when loss is above 2%, and by 1.1 after 3 clean reports, within a 2–30 Mbps range. The stream starts at 12 Mbps.
- **Liveness**: the client pings every second. Either side drops the session after 5 seconds of silence.
- **Stream size**: the host captures the main display at native pixel resolution, scaled down so the long edge fits within both 1920 px and the phone's long edge.

## What has and hasn't been verified

This prototype was written on a Linux VM without Xcode. CI compiles it on macOS, but nothing has run on real hardware yet.

| Part | Status |
|---|---|
| `PocketMacProtocol` (protocol, framing, reassembly, reliable input, HEVC parsing, bitrate, keyboard layout and hit-testing) | Built and **40 unit tests pass** with Swift 6.0.3 on Linux |
| `project.yml` | Generated successfully with XcodeGen 2.42 on Linux; both targets link the local package |
| `PocketMacTransport`, `Host/`, `Client/` (Network.framework, ScreenCaptureKit, VideoToolbox, AVFoundation, CGEvent, SwiftUI) | **Compiles** (unsigned Debug builds for macOS and generic iOS) with Xcode 16.4 on the GitHub macOS runner in CI. Package tests also pass on macOS |
| Runtime behavior (capture, encode, decode, latency, input injection, permissions, gestures, orientation switching) | **Not tested.** Needs a real Mac and iPhone |

Things most likely to need tuning on first run:

- **HEVC low-latency rate control** (`kVTVideoEncoderSpecification_EnableLowLatencyRateControl`) may be rejected on some macOS and Apple-silicon combinations. The encoder falls back to a normal hardware session and logs a warning.
- **Keyframe bursts**: a large keyframe is sent as a burst of about 100+ UDP packets with no pacing. On weak Wi-Fi this can cause loss and then a loop of keyframe requests. If that happens, lower `maxStreamDimension` or `initialBitrate` in `HostSession.Configuration`.
- **Pointer feel**: tune `TrackpadSurfaceView.pointerScale` and `PointerAcceleration`.
- **Injected modifier keys** are posted as `flagsChanged` events. Some apps may need tweaks for held-modifier shortcuts, such as holding ⌘ for the ⌘-Tab switcher.

## Not in this prototype

These are tracked in the PRD:

- CloudKit pairing and signaling, ICE/STUN hole punching, Cloudflare TURN relay fallback
- End-to-end encryption and per-device keys (the stream is currently plaintext UDP)
- A virtual display sized to the phone's top half (the host currently mirrors the main display)
- A hinge or fold posture API (laptop mode turns on whenever the window is taller than it is wide)
- Momentum scrolling, pinch-zoom, three-finger gestures, key repeat, the system (non-Mac) keyboard and non-US layouts
- Notarization and a Developer ID release pipeline
