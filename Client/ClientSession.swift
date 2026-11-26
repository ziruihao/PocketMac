import Combine
import Foundation
import Network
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

    let renderer = VideoRenderer()

    private let queue = DispatchQueue(label: "pocketmac.client.session", qos: .userInteractive)
    private var channel: DatagramChannel?
    private let reassembler = FrameReassembler()
    private var reliableSender = ReliableInputSender()
    private var timer: DispatchSourceTimer?

    private var hello: Hello?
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

    func connect(host: String, port: UInt16) {
        let screen = UIScreen.main.nativeBounds.size
        let hello = Hello(
            maxStreamWidth: UInt16(clamping: Int(max(screen.width, screen.height))),
            maxStreamHeight: UInt16(clamping: Int(min(screen.width, screen.height))),
            deviceName: UIDevice.current.name
        )
        state = .connecting
        renderer.reset()

        queue.async { [self] in
            teardown(sendBye: true)
            self.hello = hello
            helloAcked = false
            reassembler.reset()
            reliableSender.reset()
            let now = MonotonicClock.nowMicros()
            connectStartedMicros = now
            lastHeardMicros = now
            lastHelloMicros = 0

            let channel = DatagramChannel(host: host, port: port, queue: queue)
            channel.onMessage = { [weak self] message in self?.handle(message) }
            channel.onStateChange = { [weak self] state in
                if case let .failed(error) = state { self?.fail("Connection failed: \(error)") }
            }
            channel.start()
            self.channel = channel
            startTimer()
        }
    }

    func disconnect() {
        queue.async { [self] in teardown(sendBye: true) }
        state = .idle
        renderer.reset()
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
                fail("No answer from the Mac. Check the address, that PocketMac is running, and the firewall.")
            }
            return
        }

        let retransmits = reliableSender.due(nowMicros: now)
        if !retransmits.isEmpty {
            channel.send(retransmits.map { Message.input($0) })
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

        case .hello, .keyframeRequest, .input, .ping, .report:
            break
        }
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
            self?.renderer.reset()
        }
    }

    private func teardown(sendBye: Bool) {
        timer?.cancel()
        timer = nil
        if let channel {
            if sendBye { channel.close(sending: .bye) } else { channel.cancel() }
        }
        channel = nil
        helloAcked = false
    }
}
