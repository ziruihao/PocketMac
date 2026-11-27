import Combine
import Foundation
import Network
import PocketMacCloud
import PocketMacConnectivity
import PocketMacProtocol
import PocketMacTransport
import UIKit

/// Connection to one host. Networking and protocol state live on `queue`;
/// published properties are updated on the main thread.
final class ClientSession: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case streaming
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var hostName = ""
    @Published private(set) var streamSize = CGSize.zero
    @Published private(set) var statsText = ""
    @Published private(set) var progressText = ""
    @Published private(set) var connectionText = ""
    /// The Mac's focused Accessibility element is a text field.
    @Published private(set) var textInputFocused = false
    /// Bumps when that element changes, including from one text field to another.
    @Published private(set) var textFocusGeneration: UInt32 = 0

    let renderer = VideoRenderer()

    private let queue = DispatchQueue(label: "pocketmac.client.session", qos: .userInteractive)
    private var channel: MessageChannel?
    private var initiator: RemoteSessionInitiator?
    private let reassembler = FrameReassembler()
    private var reliableSender = ReliableInputSender()
    private var timer: DispatchSourceTimer?

    private var hello: Hello?
    private var viewport = Viewport(revision: 0, widthPoints: 1, heightPoints: 1, scale: 1)
    private var ackedViewportRevision: UInt16 = 0
    private var lastViewportSentMicros: UInt64 = 0
    private var helloAcked = false
    private var lastHelloMicros: UInt64 = 0
    private var lastPingMicros: UInt64 = 0
    private var lastHeardMicros: UInt64 = 0
    private var lastKeyframeRequestMicros: UInt64 = 0
    private var connectStartedMicros: UInt64 = 0
    private var roundTripMicros: UInt64 = 0
    private var reportedCompleted: UInt64 = 0
    private var reportedDropped: UInt64 = 0
    private var bytesSinceStats = 0
    private var framesSinceStats = 0
    private var lastStatsMicros: UInt64 = 0

    // MARK: - Public API (main thread)

    /// Connects to a paired Mac through iCloud signaling, ICE and Noise.
    func connect(to mac: PeerDevice, cloud: CloudServices, forceRelay: Bool) {
        state = .connecting
        progressText = "Finding a route to \(mac.name)…"
        textInputFocused = false
        textFocusGeneration = 0
        renderer.reset()
        let options = forceRelay ? IceAgent.Options.relayOnly : IceAgent.Options()
        let hello = makeHello()

        queue.async { [self] in
            teardown(sendBye: true)
            let initiator = RemoteSessionInitiator(
                identity: cloud.identity, host: mac, signaling: cloud.directory, servers: cloud.iceServers,
                options: options, queue: queue
            )
            initiator.onProgress = { [weak self] progress in
                let text: String
                switch progress {
                case .gathering: text = "Finding a route to \(mac.name)…"
                case .waitingForAnswer: text = "Waiting for \(mac.name) to answer…"
                case .connecting: text = "Connecting securely…"
                }
                DispatchQueue.main.async { self?.progressText = text }
            }
            self.initiator = initiator
            initiator.start { [weak self, weak initiator] result in
                guard let self, let initiator, self.initiator === initiator else { return }
                self.initiator = nil
                switch result {
                case let .success(channel):
                    self.adopt(channel, hello: hello)
                case .failure(.cancelled):
                    break
                case let .failure(error):
                    self.fail(error.description)
                }
            }
        }
    }

    /// Debug mode: plaintext UDP to a typed address on the local network.
    func connect(host: String, port: UInt16) {
        state = .connecting
        progressText = "Connecting to \(host)…"
        textInputFocused = false
        textFocusGeneration = 0
        renderer.reset()
        let hello = makeHello()

        queue.async { [self] in
            teardown(sendBye: true)
            adopt(DatagramChannel(host: host, port: port, queue: queue), hello: hello)
        }
    }

    func disconnect() {
        queue.async { [self] in teardown(sendBye: true) }
        state = .idle
        textInputFocused = false
        textFocusGeneration = 0
        renderer.reset()
    }

    /// Tells the host the size of the area showing the desktop, in points, so
    /// it can resize its virtual display. Safe to call from any thread.
    func updateViewport(size: CGSize, scale: CGFloat) {
        guard size.width >= 1, size.height >= 1 else { return }
        queue.async { [self] in
            let candidate = Self.makeViewport(revision: viewport.revision &+ 1, size: size, scale: scale)
            guard !candidate.sameGeometry(as: viewport) else { return }
            viewport = candidate
            hello?.viewport = candidate
            if helloAcked { sendViewport(now: MonotonicClock.nowMicros()) }
        }
    }

    /// Main thread only (reads UIScreen).
    private func makeHello() -> Hello {
        let screen = UIScreen.main
        let native = screen.nativeBounds.size
        // StreamScreen reports the exact desktop area once it lays out; until
        // then assume its layout: the top half in portrait, everything in landscape.
        let bounds = screen.bounds.size
        let desktop = bounds.height > bounds.width ? CGSize(width: bounds.width, height: bounds.height / 2) : bounds
        let initialViewport = Self.makeViewport(revision: 0, size: desktop, scale: screen.scale)
        return Hello(
            maxStreamWidth: UInt16(clamping: Int(max(native.width, native.height))),
            maxStreamHeight: UInt16(clamping: Int(min(native.width, native.height))),
            deviceName: UIDevice.current.name,
            viewport: initialViewport
        )
    }

    private static func makeViewport(revision: UInt16, size: CGSize, scale: CGFloat) -> Viewport {
        Viewport(
            revision: revision,
            widthPoints: UInt16(clamping: Int(size.width.rounded())),
            heightPoints: UInt16(clamping: Int(size.height.rounded())),
            scale: Float(min(max(scale, 1), 8))
        )
    }

    private func adopt(_ channel: MessageChannel, hello: Hello) {
        self.hello = hello
        viewport = hello.viewport
        ackedViewportRevision = hello.viewport.revision
        helloAcked = false
        reassembler.reset()
        reliableSender.reset()
        let now = MonotonicClock.nowMicros()
        connectStartedMicros = now
        lastHeardMicros = now
        lastHelloMicros = 0

        channel.onMessage = { [weak self] message in self?.handle(message) }
        channel.onClose = { [weak self] reason in self?.fail(reason) }
        channel.start()
        self.channel = channel
        let description = channel.isEncrypted ? channel.remoteDescription : "Unencrypted, \(channel.remoteDescription)"
        DispatchQueue.main.async { [weak self] in self?.connectionText = description }
        startTimer()
    }

    /// Safe to call from any thread.
    func send(_ event: InputEvent) {
        queue.async { [self] in
            guard let channel, helloAcked else { return }
            let envelope = reliableSender.envelope(for: event, nowMicros: MonotonicClock.nowMicros())
            channel.send(.input(envelope))
        }
    }

    // MARK: - Queue-confined

    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard let channel else { return }
        let now = MonotonicClock.nowMicros()

        if !helloAcked {
            if now &- lastHelloMicros > 500_000, let hello {
                channel.send(.hello(hello))
                lastHelloMicros = now
            }
            if now &- connectStartedMicros > 10_000_000 {
                fail(channel.isEncrypted
                    ? "Connected, but the Mac did not start streaming. Check PocketMac's Screen Recording permission on the Mac."
                    : "No answer from the Mac. Check the address, that unencrypted LAN connections are enabled in PocketMac's Debug menu, and the firewall.")
            }
            return
        }

        let retransmits = reliableSender.due(nowMicros: now)
        if !retransmits.isEmpty {
            channel.send(retransmits.map { Message.input($0) })
        }

        if ackedViewportRevision != viewport.revision, now &- lastViewportSentMicros > 300_000 {
            sendViewport(now: now)
        }

        if reassembler.expireStale(nowMicros: now, timeoutMicros: 150_000) {
            requestKeyframe(now: now)
        }

        if now &- lastPingMicros >= 1_000_000 {
            lastPingMicros = now
            channel.send(.ping(timestampMicros: now))
            let completed = reassembler.framesCompleted
            let dropped = reassembler.framesDropped
            channel.send(.report(ClientReport(
                framesReceived: UInt32(clamping: completed &- reportedCompleted),
                framesDropped: UInt32(clamping: dropped &- reportedDropped),
                roundTripMicros: UInt32(clamping: roundTripMicros)
            )))
            reportedCompleted = completed
            reportedDropped = dropped
            publishStats(now: now)
        }

        if now &- lastHeardMicros > 5_000_000 {
            fail("Lost connection to the Mac.")
        }
    }

    private func handle(_ message: Message) {
        let now = MonotonicClock.nowMicros()
        lastHeardMicros = now

        switch message {
        case let .helloAck(ack):
            let firstAck = !helloAcked
            helloAcked = true
            ackedViewportRevision = ack.viewportRevision
            let size = CGSize(width: Int(ack.streamWidth), height: Int(ack.streamHeight))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hostName = ack.hostName
                self.streamSize = size
                if self.state == .connecting { self.state = .streaming }
            }
            if firstAck { requestKeyframe(now: now) }

        case let .videoFragment(fragment):
            bytesSinceStats += fragment.payload.count
            switch reassembler.insert(fragment, arrivalMicros: now) {
            case let .frame(frame):
                framesSinceStats += 1
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if !self.renderer.render(frame) {
                        self.queue.async { self.requestKeyframe(now: MonotonicClock.nowMicros()) }
                    }
                }
            case .needsKeyframe:
                requestKeyframe(now: now)
            case .pending, .ignored:
                break
            }

        case let .inputAck(nextExpected):
            reliableSender.acknowledge(nextExpected: nextExpected)

        case let .pong(sent):
            roundTripMicros = now &- sent

        case .bye:
            fail("The Mac ended the session.")

        case let .textInputFocus(focused, generation):
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.textInputFocused != focused { self.textInputFocused = focused }
                if self.textFocusGeneration != generation { self.textFocusGeneration = generation }
            }

        case .hello, .keyframeRequest, .input, .ping, .report, .viewport:
            break
        }
    }

    private func sendViewport(now: UInt64) {
        lastViewportSentMicros = now
        channel?.send(.viewport(viewport))
    }

    private func requestKeyframe(now: UInt64) {
        guard now &- lastKeyframeRequestMicros > 200_000 else { return }
        lastKeyframeRequestMicros = now
        channel?.send(.keyframeRequest)
    }

    private func publishStats(now: UInt64) {
        let seconds = max(Double(now &- lastStatsMicros) / 1_000_000, 0.001)
        let text = String(
            format: "%.0f fps · %.1f Mbps · %.0f ms · %llu lost",
            Double(framesSinceStats) / seconds,
            Double(bytesSinceStats) * 8 / seconds / 1_000_000,
            Double(roundTripMicros) / 1000,
            reassembler.framesDropped
        )
        framesSinceStats = 0
        bytesSinceStats = 0
        lastStatsMicros = now
        DispatchQueue.main.async { [weak self] in self?.statsText = text }
    }

    private func fail(_ reason: String) {
        teardown(sendBye: false)
        DispatchQueue.main.async { [weak self] in
            self?.state = .failed(reason)
            self?.textInputFocused = false
            self?.textFocusGeneration = 0
            self?.renderer.reset()
        }
    }

    private func teardown(sendBye: Bool) {
        initiator?.cancel()
        initiator = nil
        timer?.cancel()
        timer = nil
        if let channel {
            if sendBye { channel.close(sending: .bye) } else { channel.cancel() }
        }
        channel = nil
        helloAcked = false
    }
}
