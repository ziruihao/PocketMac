# Set up PocketMac

[Overview](../README.md) · [Build and run](#build-and-run) · [Using PocketMac](#using-pocketmac) · [Troubleshooting](#troubleshooting)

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

### 3. Optional relay for restricted networks

You can skip this step for your first connection on home Wi-Fi.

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

See [Development](development.md#running-the-tests) for the Worker tests.

## Build and run

### Mac host

1. Select the **PocketMacHost** scheme and **My Mac**, then Run (⌘R). The app has no Dock icon; it shows a laptop icon in the menu bar.
2. Click the icon and grant both permissions:
   - **Screen Recording**: click *Grant…*, enable PocketMac in System Settings > Privacy & Security > Screen & System Audio Recording, then **quit and relaunch** the app (macOS only applies this grant at launch).
   - **Accessibility**: click *Grant…* and enable PocketMac in System Settings > Privacy & Security > Accessibility. Without it macOS silently drops injected mouse and keyboard events.
3. The **iCloud** section should show "Ready" and this Mac's key code (for example `3F2A-91C0-7B4E`). If it says the entitlement is missing or iCloud is unavailable, recheck setup step 2 and that the Mac is signed in to iCloud.
4. While a phone is connected, the Mac has an extra display named **PocketMac** sized to the phone. It starts as an empty desktop: drag windows onto it (it appears in System Settings > Displays like any monitor), or turn on **Mirror main display** in the menu to stream your main screen instead. The switch takes effect immediately.

Debug builds are re-signed on each build, and macOS can treat each build as a new app. If permissions seem granted but stop working after a rebuild, remove PocketMac from both lists in System Settings and grant again. Running from a stable location (Product > Archive, or copying the built `.app` to `/Applications`) avoids this.

### iPhone client

1. Plug in the iPhone (or pair it wirelessly), enable Developer Mode on it (Settings > Privacy & Security > Developer Mode), select the **PocketMacClient** scheme and the phone, then Run.
2. Allow **Local Network** access when iOS asks. Direct connections on the same Wi-Fi use it.
3. Your Mac appears under **Your Macs** within a few seconds (pull to refresh). The Mac's menu lists the phone under **Paired iPhones**. Compare the key codes on both devices to confirm the pairing.
4. Tap the Mac to connect. The phone gathers network candidates, sends an offer through iCloud, waits for the Mac's answer, then runs connectivity checks and the encrypted handshake. The stream's ⋯ overlay shows whether the path is direct or relayed.

## Using PocketMac

- **Portrait (laptop mode)**: the top half is the desktop and the bottom half is the keyboard plus trackpad.
- **Landscape**: the full-screen desktop, and the whole screen acts as a trackpad.
- **Trackpad**: one finger moves the pointer, tap to click, tap twice quickly to double-click, two-finger tap to right-click, two-finger drag to scroll, and press-and-hold then drag to click-drag.
- **Keyboard**: each key registers on first contact, and several fingers can be down at once. Character keys show an iOS-style popup preview; other keys highlight and shrink slightly. Every press gives a light haptic. Modifier keys latch. Tap ⌘ then C to send ⌘C; the modifier releases after the next key. Tap a latched modifier again to cancel it. Caps lock toggles. The key codes assume a US (ANSI) keyboard layout on the Mac.
- **Stats and Disconnect**: the ⋯ button in the corner of the desktop shows fps, bitrate, RTT, lost frames and the connection path, and has a Disconnect button.

To unpair a device, swipe it away under **Your Macs** on the phone or click **Forget** next to it in the Mac's menu. It deletes the device's record from your iCloud database. A device re-registers the next time its app launches.

## Troubleshooting

- **CloudKit signing**: provisioning errors about the iCloud container or `aps-environment` (see setup step 2). On macOS, the menu reports a missing iCloud entitlement instead of crashing.
- **Push delivery**: if offers take up to 10 seconds to reach the Mac, silent pushes aren't arriving and the poll is picking them up. Check that push is enabled on the host App ID.
- **Keyframe bursts**: a large keyframe is sent as a burst of about 100+ UDP packets with no pacing. On weak Wi-Fi, or through a relay, this can cause loss and then a loop of keyframe requests. If the socket reports `ENOBUFS`, or the stream keeps re-keyframing, lower `maxStreamDimension` or `initialBitrate` in `HostSession.Configuration`.
- **HEVC low-latency rate control** (`kVTVideoEncoderSpecification_EnableLowLatencyRateControl`) may be rejected on some macOS and Apple-silicon combinations. The encoder falls back to a normal hardware session and logs a warning.
- **Pointer feel**: tune `TrackpadSurfaceView.pointerScale` and `PointerAcceleration`.
- **Injected modifier keys** are posted as `flagsChanged` events. Some apps may need tweaks for held-modifier shortcuts, such as holding ⌘ for the ⌘-Tab switcher.

See also [network limits](development.md#known-limits) and [debug modes](development.md#debug-modes).
