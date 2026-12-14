# PocketMac

Stream your Mac desktop to a foldable iPhone held half-folded like a mini laptop: the top half shows the screen, the bottom half has a keyboard and trackpad.

The phone finds your Mac through iCloud and connects from anywhere: same Wi-Fi, cellular, or another network. Devices signed in to the same Apple ID pair automatically. Connections use ICE (STUN hole punching) and fall back to a Cloudflare TURN relay, and the stream and input are end-to-end encrypted with per-device keys (Noise KK). A plaintext manual-IP mode remains as a debug option.

By default the Mac gives the phone its own virtual display sized to the phone's desktop area (with a menu toggle to mirror the main display instead).

## Repository layout

```
project.yml                        XcodeGen spec for both apps (generates PocketMac.xcodeproj)
Config/PocketMac.xcconfig          CloudKit container, TURN Worker host/token, push environment
Config/Local.xcconfig.example      Template for your git-ignored personal settings
Packages/PocketMacKit/             Shared Swift package
  Sources/PocketMacProtocol/       Wire protocol, framing, reliable input, HEVC helpers, keyboard layout
  Sources/PocketMacCrypto/         Noise_KK_25519_ChaChaPoly_SHA256 handshake, encrypted datagrams, device keys
  Sources/PocketMacConnectivity/   UDP sockets, STUN, TURN client, ICE agent, encrypted channel, signaling + connectors
  Sources/PocketMacCloud/          CloudKit device registry and signaling, Keychain identity, TURN credential client
  Sources/PocketMacTransport/      Network.framework UDP channel + listener (debug LAN mode only)
  Tests/                           XCTest suites (run on Linux and macOS)
Host/                              macOS menu-bar app (ScreenCaptureKit -> VideoToolbox HEVC; CGVirtualDisplay; CGEvent input injection)
Client/                            iOS app (HEVC decode/render; laptop mode in portrait, full-screen trackpad in landscape)
worker/                            Cloudflare Worker that mints short-lived TURN credentials
.github/workflows/ci.yml           Linux package tests (incl. a real TURN relay via coturn), Worker tests, macOS app builds
```

## Requirements

- A Mac on **macOS 14 Sonoma or later** with **Xcode 16 or later**.
- An iPhone on **iOS 17 or later** (built for the iPhone Duo, works on any iPhone).
- A **paid Apple Developer Program** membership (CloudKit and push notifications need it).
- Both devices signed in to the **same Apple ID**, with iCloud enabled.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- For connections across networks that block direct paths: a **Cloudflare account** (free plan works) with Realtime TURN, plus Node.js 18+ to deploy the Worker.

## One-time setup

### 1. Personal build settings

```bash
git clone git@github.com:ziruihao/PocketMac.git
cd PocketMac
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Edit `Config/Local.xcconfig`:

- `DEVELOPMENT_TEAM`: your 10-character team ID (developer.apple.com > Account > Membership details).
- `POCKETMAC_TURN_WORKER_HOST` and `POCKETMAC_TURN_APP_TOKEN`: fill in after step 3. Leave them empty to run without a relay.
- If the bundle IDs `com.ziruihao.PocketMac.host` / `.client` or the container `iCloud.com.ziruihao.pocketmac` are taken in your account, change `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml` and set `POCKETMAC_CLOUDKIT_CONTAINER` in `Local.xcconfig`. Container IDs must start with `iCloud.`.

`Local.xcconfig` is git-ignored, so the TURN app token stays out of the repo.

### 2. CloudKit container, iCloud and push capabilities

Both apps share one CloudKit container. They store each device's public key in your **private** database (only your Apple ID can read it) and exchange connection offers through it.

1. In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list/cloudContainer), click **+**, choose **iCloud Containers**, and register `iCloud.com.ziruihao.pocketmac` (or your own ID from step 1).
2. Generate and open the project:

   ```bash
   xcodegen generate
   open PocketMac.xcodeproj
   ```

3. For **each** target (`PocketMacHost`, `PocketMacClient`), open **Signing & Capabilities**. Check that your team is selected and **Automatically manage signing** is on. The entitlements already request **iCloud (CloudKit)** with the container and **Push Notifications**. Xcode registers the App IDs with those capabilities on the first build.
4. If Xcode reports that the profile doesn't include the iCloud container, go to **Identifiers**, open each App ID (`com.ziruihao.PocketMac.host`, `com.ziruihao.PocketMac.client`), and do two things. Enable **iCloud**, choosing *Include CloudKit support*, then click *Edit* and tick the container. Then enable **Push Notifications**. Save, and click *Try Again* in Xcode.

The record types (`Device`, `Signal`) and the `PocketMac` zone are created automatically the first time a Debug build runs (CloudKit's Development environment creates schema on demand).

**Development vs Production**: Debug builds from Xcode use CloudKit's *Development* environment and the push sandbox. Release, TestFlight and Developer ID builds use *Production*. A Mac and a phone only see each other when both use the **same** environment. Before your first Release or Developer ID build, open the [CloudKit Console](https://icloud.developer.apple.com/), select the container, and click **Deploy Schema Changes…** to copy the schema to Production. Release builds request the production push environment automatically (`POCKETMAC_APS_ENVIRONMENT` in `project.yml`).

On the iPhone, check Settings > [your name] > iCloud: iCloud must be on, and PocketMac must be allowed if it appears in the app list.

### 3. Cloudflare TURN relay and credential Worker (optional but recommended)

Direct connections fail on networks with symmetric NAT or blocked UDP (some cellular carriers, hotels, corporate Wi-Fi). Traffic then goes through Cloudflare's TURN relay. The relay only ever sees encrypted packets.

The long-term TURN key must not ship inside the apps. The tiny Worker in `worker/` keeps it as a Cloudflare secret, and the apps ask the Worker for credentials that expire after 12 hours.

1. In the [Cloudflare dashboard](https://dash.cloudflare.com/), go to **Realtime > TURN Server** and click **Create**. Copy the **Turn Token ID** and the **API Token**; the token is shown only once.
2. Deploy the Worker:

   ```bash
   cd worker
   npx wrangler login
   npx wrangler secret put TURN_KEY_ID          # paste the Turn Token ID
   npx wrangler secret put TURN_KEY_API_TOKEN   # paste the API Token
   openssl rand -base64 32                      # generate an app token, then:
   npx wrangler secret put APP_TOKEN            # paste that app token
   npx wrangler deploy
   ```

   `deploy` prints the Worker URL, e.g. `https://pocketmac-turn.<your-subdomain>.workers.dev`. If deploy fails on the `[[ratelimits]]` block in `wrangler.toml`, your plan may not support the rate-limiting binding. Delete that block, or change `namespace_id` if `7301` clashes with another Worker.

3. Check it works:

   ```bash
   curl -s -X POST -H "Authorization: Bearer <APP_TOKEN>" \
     https://pocketmac-turn.<your-subdomain>.workers.dev/turn-credentials
   ```

   The response lists `iceServers` with `turn:` URLs, a username and a credential.

4. In `Config/Local.xcconfig`, set `POCKETMAC_TURN_WORKER_HOST` to the host name only (no `https://`; `//` starts a comment in xcconfig files), and set `POCKETMAC_TURN_APP_TOKEN` to the app token. Rebuild both apps.

Each app sends the token as a bearer token, and the Worker limits each device to 20 requests a minute. The token is embedded in the app binary. Someone who extracts it could mint TURN credentials and spend your relay bandwidth. If that happens, rotate it with `wrangler secret put APP_TOKEN`. Cloudflare TURN includes 1,000 GB a month free, then bills per GB.

You can run the Worker's tests with `cd worker && npm test`.

## Build and run

### Mac host

1. Select the **PocketMacHost** scheme and **My Mac**, then Run (⌘R). The app has no Dock icon; it shows a laptop icon in the menu bar.
2. Click the icon and grant both permissions:
   - **Screen Recording**: click *Grant…*, enable PocketMac in System Settings > Privacy & Security > Screen & System Audio Recording, then **quit and relaunch** the app (macOS only applies this grant at launch).
   - **Accessibility**: click *Grant…* and enable PocketMac in System Settings > Privacy & Security > Accessibility. Without it macOS silently drops injected mouse and keyboard events.
3. The **iCloud** section should show "Ready" and this Mac's key code (for example `3F2A-91C0-7B4E`). If it says the entitlement is missing or iCloud is unavailable, recheck setup step 2 and that the Mac is signed in to iCloud.
4. While a phone is connected, the Mac has an extra display named **PocketMac** sized to the phone. It starts as an empty desktop: drag windows onto it (it appears in System Settings > Displays like any monitor), or turn on **Mirror main display** in the menu to stream your main screen instead. The switch takes effect immediately.
5. While connected in virtual display mode, use **Display → Resolution** in the Mac menu. Move left for larger text or right for more space. Releasing the slider switches modes without disconnecting. PocketMac remembers the choice separately for each viewport size.

Debug builds are re-signed on each build, and macOS can treat each build as a new app. If permissions seem granted but stop working after a rebuild, remove PocketMac from both lists in System Settings and grant again. Running from a stable location (Product > Archive, or copying the built `.app` to `/Applications`) avoids this.

### iPhone client

1. Plug in the iPhone (or pair it wirelessly), enable Developer Mode on it (Settings > Privacy & Security > Developer Mode), select the **PocketMacClient** scheme and the phone, then Run.
2. Allow **Local Network** access when iOS asks. Direct connections on the same Wi-Fi use it.
3. Your Mac appears under **Your Macs** within a few seconds (pull to refresh). The Mac's menu lists the phone under **Paired iPhones**. Compare the key codes on both devices to confirm the pairing.
4. Tap the Mac to connect. The phone gathers network candidates, sends an offer through iCloud, waits for the Mac's answer, then runs connectivity checks and the encrypted handshake.

Usage:

- **Portrait (laptop mode)** keeps the desktop above the trackpad. With a matching Mac host, focusing a supported, non-password text field slides in dictation controls on the right. Tap the keyboard icon to type manually at any time. Tap the desktop preview to dismiss the keyboard without clicking the Mac.
- **Dictation** uses Apple Speech on the iPhone and requires microphone and Speech Recognition permissions. Tap the mic to start, then Stop to insert the transcript or Return to insert it and press Enter. Recording ends automatically after 50 seconds. Only the finished text goes to the Mac. If on-device recognition is unavailable for your language, use the keyboard.
- **Clear** cancels a recording in progress. After insertion it removes the latest dictation or contiguous text typed from the phone, provided the Mac app supports Accessibility text editing and the field, caret and text still match. Return on its own sends Enter. The Copy and Paste buttons below these controls use the Mac clipboard.
- **Landscape**: the full-screen desktop, and the whole screen acts as a trackpad. Landscape is not laptop mode, so the keyboard does not replace it.
- **Trackpad**: the same gestures a Mac trackpad produces, posted to the Mac as its own events. One finger moves the pointer, tap to click, tap twice quickly to double-click, press-and-hold then drag to click-drag, two-finger tap to right-click, two-finger drag to scroll (flick to coast, touch again to stop, and scroll horizontally for page swipes in supported apps), pinch to zoom, a three-finger swipe for spaces (left and right follow the fingers), Mission Control (three fingers up) and App Exposé (three fingers down), and a four- or five-finger pinch for whichever of Launchpad or Show Desktop macOS maps that pinch to.
- **Keyboard**: iOS sends committed text to the Mac, with autocorrection and automatic capitalization off. Tap ⌘, ⌥ or ⌃ above the keyboard to latch a modifier for the next key. Tap it again to cancel. Shortcuts use the US Mac layout. Copy and Paste send ⌘C and ⌘V to the active Mac app and clear any latched modifiers. Both use the Mac clipboard. Tab, Esc and keyboard dismissal are also available.
- **Disconnect**: tap the power icon at the top left of the trackpad to return to Your Macs. If typing, dismiss the keyboard first. The Mac host stays running.

To unpair a device, swipe it away under **Your Macs** on the phone or click **Forget** next to it in the Mac's menu. It deletes the device's record from your iCloud database. A device re-registers the next time its app launches.

### Debug modes

- **Force TURN relay** (phone, Debug section): only relay candidates are used, so the stream always goes through Cloudflare. Use it to test the relay path from the same network.
- **Manual-IP LAN mode (unencrypted)**: on the Mac, open Debug and turn on **Allow unencrypted LAN connections**. The Mac then listens on UDP 50750 (port configurable) and lists its addresses. On the phone, enter one of them under Debug and tap **Connect by IP (unencrypted)**. This is the original prototype path: plaintext and no iCloud. It is off by default.

### Running the tests

```bash
cd Packages/PocketMacKit
swift test          # macOS or Linux (Swift 5.9+)
```

The TURN relay test runs only when `POCKETMAC_TEST_TURN=host:port:user:password` points at a TURN server. CI starts coturn for it:

```bash
turnserver --listening-ip=127.0.0.1 --relay-ip=127.0.0.1 --user=test:secret --realm=pocketmac.test \
  --lt-cred-mech --allow-loopback-peers --no-tls --no-dtls --no-cli &
POCKETMAC_TEST_TURN=127.0.0.1:3478:test:secret swift test
```

## Architecture

### Pairing and signaling (CloudKit)

Each device generates a Curve25519 key pair on first launch. The private key stays in the Keychain, is device-only, and never syncs. The device publishes a `Device` record (ID, name, Mac or iPhone, public key, last seen) in the custom zone `PocketMac` of your private CloudKit database. Every device in that zone is trusted. That is what makes pairing automatic for one Apple ID; the key codes shown on both devices let you confirm the pairing.

Connection setup uses `Signal` records in the same zone:

1. The phone gathers ICE candidates and fetches TURN credentials from the Worker. It then writes an **offer** containing its ICE username fragment, password and candidates.
2. A zone subscription sends the Mac a silent push, and the Mac reads the zone's change feed. Silent pushes can be delayed or dropped, so the Mac also polls every 10 seconds. While waiting for an answer, the phone polls every second.
3. The Mac checks that the sender is one of your phones, gathers its own candidates, and writes an **answer** (or a **reject** with a reason).
4. The recipient deletes each signal after reading it, and signals older than 10 minutes are swept.

There is no trickle ICE: each side sends all its candidates at once, after about 2.5 seconds of gathering at most.

### Connectivity (ICE, STUN, TURN)

`PocketMacConnectivity` is a small pure-Swift ICE implementation over BSD UDP sockets, one per address family:

- **Candidates**: host addresses, server-reflexive via STUN (`stun.cloudflare.com:3478` plus the Worker's servers), and relayed via TURN (RFC 8656 allocations with ChannelBind).
- **Checks**: STUN binding requests with short-term credentials (RFC 8445 message integrity and fingerprint). The phone is the controlling agent. It nominates the best working pair with USE-CANDIDATE, preferring direct pairs and waiting up to 1 second for one before settling on the relay.
- The relay path is UDP to Cloudflare on port 3478. TURN over TCP or TLS isn't supported yet.

### Encryption (Noise KK)

After ICE picks a path, the phone and Mac run a **Noise_KK_25519_ChaChaPoly_SHA256** handshake: both sides already know each other's static public key from iCloud. The prologue binds the session ID and both ICE username fragments, so the handshake can't be replayed into another session.

Every PocketMac message after the handshake is sealed with ChaCha20-Poly1305. The packet carries an explicit 64-bit counter, because UDP can lose and reorder packets, and a 1,024-packet sliding window rejects replays. Each packet adds 25 bytes, so video fragments shrink to 1,160 bytes to stay under the IPv6 minimum MTU. Packet type bytes are `0xF0`–`0xF2`, which don't collide with STUN or TURN channel data. iCloud, the Worker and the TURN relay never see keys or plaintext.

### Streaming protocol

```
Mac host                                                   iPhone client
SCStream (NV12, <=60 fps, cursor) -> VTCompressionSession  channel -> FrameReassembler -> AVSampleBufferDisplayLayer
 HEVC Main, real-time, no B-frames,   -> VideoFragmenter   (hardware HEVC decode, frames displayed immediately)
 low-latency rate control when available -> channel        Keyboard / Trackpad -> InputEvent -> reliable or unreliable
CGEvent injection <- OrderedReliableReceiver <- channel
```

The wire protocol (`PocketMacProtocol`) uses big-endian binary messages, each starting with a 4-byte header: the magic `PM`, a version byte and a type byte. It runs unchanged over the encrypted channel or the debug plaintext UDP channel.

- **Handshake**: the client sends `hello` (its screen size, device name and viewport) every 500 ms until the host replies with `helloAck`, which carries the stream size and the viewport revision it applied. A new connection takes over the session. The wire version is 2; version 1 builds cannot talk to it.
- **Viewport**: the area of the phone that shows the desktop, in points plus the screen scale: the top half in laptop mode, the whole screen in landscape. When it changes (rotation), the client sends a `viewport` message with a new revision and resends it every 300 ms until a `helloAck` echoes that revision.
- **Video**: each encoded frame is a 4-byte length-prefixed HEVC access unit. Keyframes carry VPS, SPS and PPS in front of the slices, so the client can rebuild its decoder from any keyframe. Frames are split into fragments of at most 1,160 bytes. Frame IDs are contiguous, so any gap means loss. After a loss the client drops delta frames and sends `keyframeRequest` (throttled to one every 200 ms). The host then re-encodes the last captured frame as a keyframe. That re-encode matters because ScreenCaptureKit sends no new frames while the screen is static. Incomplete frames time out after 150 ms for the same reason.
- **Input**: pointer moves, scrolls, pinches and swipes are sent once (fire-and-forget). Clicks, keys and text go through a small reliable, ordered channel: sequence numbers, a cumulative `inputAck` from the host, and retransmission every 40 ms. The host holds back anything that arrives after a gap, so a key-up can never overtake its key-down and leave a key stuck. The host watches the Accessibility focused element and sends `textInputFocus` (a bool plus a generation that changes with the element) when it is a text field, and again about once a second so a lost datagram recovers.
- **Adaptive bitrate**: the client sends a `report` every second (frames received, frames dropped, RTT). The host adjusts with AIMD: it multiplies the bitrate by 0.75 when loss is above 2%, and by 1.1 after 3 clean reports, within a 2–30 Mbps range. The stream starts at 12 Mbps.
- **Liveness**: the client pings every second. Either side drops the session after 5 seconds of silence.
- **Virtual display** (default): on connect the host creates a display with the private `CGVirtualDisplay` API (`Host/PMVirtualDisplay.m`). The video size follows the viewport at the phone's native pixels, capped at 2880 px on the long edge. macOS can offer several logical resolutions for that same video size. The slider lists modes that match the viewport aspect ratio and marks HiDPI modes. ScreenCaptureKit captures that display, the pointer is confined to it, and it is removed when the client disconnects. Rotating resizes the display in place after a 150 ms settle delay. If the private classes are missing or macOS refuses the display, the host mirrors the main display for that session and shows why in the menu.
- **Mirror main display** (menu toggle): the host captures the main display at native pixel resolution, scaled down so the long edge fits within both 1920 px and the phone's long edge. The phone letterboxes it.

## What has and hasn't been verified

This code was written on a Linux VM without Xcode or Apple devices.

| Part | Status |
|---|---|
| `PocketMacProtocol` | Unit tests pass on Linux (Swift 6.0) and macOS (CI) |
| `PocketMacCrypto` (Noise KK, encrypted datagrams, replay window) | Unit tests pass, including the published cacophony test vector for Noise_KK_25519_ChaChaPoly_SHA256 |
| STUN encoding | Matches the RFC 5769 test vectors |
| ICE agent, TURN client, encrypted channel | Integration tests pass over loopback: direct, server-reflexive (fake STUN server), and **relayed through a real coturn TURN server** in CI. The relay test checks that both peers' traffic goes through the relay. Signaling and connectors are tested end to end with an in-memory signaling hub |
| TURN credential Worker | Unit tests (auth, TTL, Cloudflare request shape, port-53 filtering, rate limiting) pass on Node 22. **Not yet called against the real Cloudflare API** |
| `project.yml` | Generated with XcodeGen 2.42 on Linux. Both targets link all package products and get the iCloud, push and background-mode entitlements and keys |
| `PocketMacCloud` CloudKit code, `Host/`, `Client/` | **Compiles** for macOS and iOS in CI (unsigned). Never run: CloudKit needs a signed build on a real device and iCloud account |
| On-device behavior | **Not tested.** Pairing, silent pushes, hole punching on real NATs, Cloudflare TURN, handshake latency, capture, encode, decode and input all need a Mac and an iPhone |

Things most likely to need attention on first run:

- **CloudKit signing**: provisioning errors about the iCloud container or `aps-environment` (see setup step 2). On macOS, the menu reports a missing iCloud entitlement instead of crashing.
- **Push delivery**: if offers take up to 10 seconds to reach the Mac, silent pushes aren't arriving and the poll is picking them up. Check that push is enabled on the host App ID.
- **Keyframe bursts**: a large keyframe is sent as a burst of about 100+ UDP packets with no pacing. On weak Wi-Fi, or through a relay, this can cause loss and then a loop of keyframe requests. If the socket reports `ENOBUFS`, or the stream keeps re-keyframing, lower `maxStreamDimension` or `initialBitrate` in `HostSession.Configuration`.
- **HEVC low-latency rate control** (`kVTVideoEncoderSpecification_EnableLowLatencyRateControl`) may be rejected on some macOS and Apple-silicon combinations. The encoder falls back to a normal hardware session and logs a warning.
- **Pointer feel**: tune `TrackpadInterpreter.Configuration` (`pointerScale`, `scrollGain`, `movementSlop`) and `PointerAcceleration`.
- **Injected modifier keys** are posted as `flagsChanged` events. Some apps may need tweaks for held-modifier shortcuts, such as holding ⌘ for the ⌘-Tab switcher.

## Known limits

- **No ICE restart**: if the network changes mid-session (Wi-Fi to cellular), the stream drops after 5 seconds and you reconnect from the list.
- **No TURN over TCP or TLS**: networks that block all outbound UDP can't connect.
- **NAT64-only networks** (some cellular carriers) usually need the relay: IPv4 host candidates aren't translated.
- **No trickle ICE**: candidates that take longer than about 2.5 seconds to gather are left out.
- **Worker auth is a shared app token** baked into the apps. A stronger option is to verify a CloudKit web auth token in the Worker.
- **Trust is "same Apple ID"**: anyone who can write to your private iCloud database can add a device. That is the same trust boundary as your iCloud account.

## Not built yet

These are tracked in the PRD:

- A hinge or fold posture API (laptop mode turns on whenever the window is taller than it is wide)
- Key repeat and non-US layouts for the custom Mac keyboard
- Three-finger swipes and the four- and five-finger pinch are posted as the system dock-swipe event (horizontal, vertical, and pinch axes). That private event layout is the one macOS 26 still accepts; a later macOS may ignore it
- Notarization and a Developer ID release pipeline
