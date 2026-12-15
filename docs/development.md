# Developing PocketMac

[Overview](../README.md) · [Setup](setup.md) · [Tests](#running-the-tests) · [Architecture](#architecture) · [Known limits](#known-limits)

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

## Running the tests

Run `cd worker && npm test` for the relay Worker. For the Swift packages, start at the repository root.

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

## Debug modes

- **Force TURN relay** (phone, Debug section): only relay candidates are used, so the stream always goes through Cloudflare. Use it to test the relay path from the same network.
- **Manual-IP LAN mode (unencrypted)**: on the Mac, open Debug and turn on **Allow unencrypted LAN connections**. The Mac then listens on UDP 50750 (port configurable) and lists its addresses. On the phone, enter one of them under Debug and tap **Connect by IP (unencrypted)**. This is the original prototype path: plaintext and no iCloud. It is off by default.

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
- **Input**: pointer moves and scrolls are sent once (fire-and-forget). Clicks, keys and text go through a small reliable, ordered channel: sequence numbers, a cumulative `inputAck` from the host, and retransmission every 40 ms. The host holds back anything that arrives after a gap, so a key-up can never overtake its key-down and leave a key stuck.
- **Adaptive bitrate**: the client sends a `report` every second (frames received, frames dropped, RTT). The host adjusts with AIMD: it multiplies the bitrate by 0.75 when loss is above 2%, and by 1.1 after 3 clean reports, within a 2–30 Mbps range. The stream starts at 12 Mbps.
- **Liveness**: the client pings every second. Either side drops the session after 5 seconds of silence.
- **Virtual display** (default): on connect the host creates a display with the private `CGVirtualDisplay` API (`Host/PMVirtualDisplay.m`). Its size is the viewport at the phone's native pixels, capped at 2880 px on the long edge, as a HiDPI (2x) mode. For example, an iPhone 16 Pro in laptop mode gets 1206×1310 px, which is 603×655 pt. ScreenCaptureKit captures that display, the pointer is confined to it, and it is removed when the client disconnects. Rotating resizes the display in place after a 150 ms settle delay. If the private classes are missing or macOS refuses the display, the host mirrors the main display for that session and shows why in the menu.
- **Mirror main display** (menu toggle): the host captures the main display at native pixel resolution, scaled down so the long edge fits within both 1920 px and the phone's long edge. The phone letterboxes it.

## Known limits

- **No ICE restart**: if the network changes mid-session (Wi-Fi to cellular), the stream drops after 5 seconds and you reconnect from the list.
- **No TURN over TCP or TLS**: networks that block all outbound UDP can't connect.
- **NAT64-only networks** (some cellular carriers) usually need the relay: IPv4 host candidates aren't translated.
- **No trickle ICE**: candidates that take longer than about 2.5 seconds to gather are left out.
- **Worker auth is a shared app token** baked into the apps. A stronger option is to verify a CloudKit web auth token in the Worker.
- **Trust is "same Apple ID"**: anyone who can write to your private iCloud database can add a device. That is the same trust boundary as your iCloud account.

## Not built yet

- A hinge or fold posture API (laptop mode turns on whenever the window is taller than it is wide)
- Momentum scrolling, pinch-zoom, three-finger gestures, key repeat, the system (non-Mac) keyboard and non-US layouts
- Notarization and a Developer ID release pipeline
