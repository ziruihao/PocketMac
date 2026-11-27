import CoreMedia
import Foundation
import Network
import PocketMacProtocol
import PocketMacTransport

/// Owns the active client and the capture → encode → send pipeline. Clients
/// arrive as encrypted channels from the iCloud responder, or (debug only)
/// through the plaintext UDP listener. All state is confined to `queue`.
final class HostSession: @unchecked Sendable {
    struct Status: Equatable {
        /// The plaintext LAN debug listener.
        var isListening = false
        var port: UInt16 = PocketMacWire.defaultPort
        var clientName: String?
        var clientAddress: String?
        var clientEncrypted = false
        var streamWidth = 0
        var streamHeight = 0
        var bitrate = 0
        var roundTripMillis: Double?
        var framesSent: UInt64 = 0
        var lastError: String?
    }

    struct Configuration {
        var maxStreamDimension = 1920
        var frameRate = 60
        var minBitrate = 2_000_000
        var maxBitrate = 30_000_000
        var initialBitrate = 12_000_000
        /// Drop the client after this long without any datagram (it pings every second).
        var clientTimeoutMicros: UInt64 = 5_000_000
    }

    var onStatus: ((Status) -> Void)?

    private let configuration: Configuration
    /// Remote channels must be created on this queue (they are confined to it).
    let queue = DispatchQueue(label: "pocketmac.host.session", qos: .userInteractive)
    private let capturer = ScreenCapturer()
    private let encoder: HEVCEncoder
    private let injector = InputInjector()

    private var listener: DatagramListener?
    private var candidates: [ObjectIdentifier: (channel: MessageChannel, createdMicros: UInt64)] = [:]
    private var client: MessageChannel?
    private var lastHeardMicros: UInt64 = 0
    private var receiver = OrderedReliableReceiver()
    private var bitrateController: BitrateController
    private var nextFrameID: UInt32 = 0
    private var sessionID: UInt32 = 0
    private var captureGeneration = 0
    private var captureChain: Task<Void, Never>?
    private var timer: DispatchSourceTimer?
    private var status = Status()

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.encoder = HEVCEncoder(bitrate: configuration.initialBitrate, frameRate: configuration.frameRate)
        self.bitrateController = BitrateController(
            minBitrate: configuration.minBitrate,
            maxBitrate: configuration.maxBitrate,
            initial: configuration.initialBitrate
        )

        capturer.onFrame = { [weak self] sampleBuffer in
            self?.encoder.encode(sampleBuffer: sampleBuffer)
        }
        capturer.onStop = { [weak self] error in
            self?.queue.async {
                self?.status.lastError = "Capture stopped: \(error?.localizedDescription ?? "unknown")"
                self?.publish()
            }
        }
        encoder.onOutput = { [weak self] output in
            self?.queue.async { self?.send(output) }
        }
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [self] in
            startTimer()
            publish()
        }
    }

    /// Hands over an authenticated channel; the client's `hello` then starts streaming.
    func adopt(_ channel: MessageChannel) {
        queue.async { [self] in adoptCandidate(channel) }
    }

    func startDebugListener(port: UInt16) {
        queue.async { [self] in
            stopDebugListenerLocked()
            do {
                let listener = try DatagramListener(port: port, queue: queue)
                listener.onNewChannel = { [weak self] channel in self?.adoptCandidate(channel) }
                listener.onStateChange = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.status.isListening = true
                        self.status.lastError = nil
                    case let .failed(error):
                        self.status.isListening = false
                        self.status.lastError = "Listener failed: \(error)"
                    case .cancelled:
                        self.status.isListening = false
                    default:
                        break
                    }
                    self.publish()
                }
                listener.start()
                self.listener = listener
                status.port = port
            } catch {
                status.lastError = "Could not listen on UDP \(port): \(error)"
            }
            publish()
        }
    }

    func stopDebugListener() {
        queue.async { [self] in
            stopDebugListenerLocked()
            publish()
        }
    }

    func stop() {
        queue.async { [self] in
            disconnectClient(notify: true)
            for (_, entry) in candidates { entry.channel.cancel() }
            candidates.removeAll()
            stopDebugListenerLocked()
            timer?.cancel()
            timer = nil
            publish()
        }
    }

    private func stopDebugListenerLocked() {
        if let client, !client.isEncrypted { disconnectClient(notify: true) }
        for (id, entry) in candidates where !entry.channel.isEncrypted {
            entry.channel.cancel()
            candidates[id] = nil
        }
        listener?.cancel()
        listener = nil
        status.isListening = false
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        let now = MonotonicClock.nowMicros()
        if client != nil, now &- lastHeardMicros > configuration.clientTimeoutMicros {
            status.lastError = "Client timed out"
            disconnectClient(notify: false)
        }
        for (id, entry) in candidates where now &- entry.createdMicros > 10_000_000 {
            entry.channel.cancel()
            candidates[id] = nil
        }
        publish()
    }

    // MARK: - Channels

    private func adoptCandidate(_ channel: MessageChannel) {
        let id = ObjectIdentifier(channel)
        candidates[id] = (channel, MonotonicClock.nowMicros())
        channel.onMessage = { [weak self, weak channel] message in
            guard let self, let channel else { return }
            self.handle(message, from: channel)
        }
        channel.onClose = { [weak self, weak channel] reason in
            guard let self, let channel else { return }
            self.candidates[ObjectIdentifier(channel)] = nil
            if channel === self.client {
                self.status.lastError = "Client connection closed: \(reason)"
                self.disconnectClient(notify: false)
                self.publish()
            }
        }
        channel.start()
    }

    private func handle(_ message: Message, from channel: MessageChannel) {
        if case let .hello(hello) = message {
            accept(channel, hello: hello)
            return
        }
        guard channel === client else { return }
        lastHeardMicros = MonotonicClock.nowMicros()

        switch message {
        case .keyframeRequest:
            encoder.reencodeLastFrameAsKeyframe()
        case let .input(envelope):
            switch envelope.delivery {
            case .unreliable:
                injector.handle(envelope.event)
            case let .reliable(sequence):
                for event in receiver.receive(sequence: sequence, event: envelope.event) {
                    injector.handle(event)
                }
                channel.send(.inputAck(nextExpected: receiver.nextExpected))
            }
        case let .ping(timestamp):
            channel.send(.pong(timestampMicros: timestamp))
        case let .report(report):
            status.roundTripMillis = Double(report.roundTripMicros) / 1000
            if let newBitrate = bitrateController.ingest(
                framesReceived: Int(report.framesReceived),
                framesDropped: Int(report.framesDropped)
            ) {
                encoder.setBitrate(newBitrate)
                status.bitrate = newBitrate
            }
        case .bye:
            disconnectClient(notify: false)
            publish()
        case .hello, .helloAck, .videoFragment, .inputAck, .pong:
            break
        }
    }

    private func accept(_ channel: MessageChannel, hello: Hello) {
        lastHeardMicros = MonotonicClock.nowMicros()
        guard channel !== client else {
            // The client retransmits hello until it sees an ack.
            sendHelloAck()
            encoder.reencodeLastFrameAsKeyframe()
            return
        }

        disconnectClient(notify: true)
        candidates[ObjectIdentifier(channel)] = nil
        client = channel
        receiver.reset()
        sessionID = UInt32.random(in: 1...UInt32.max)
        bitrateController = BitrateController(
            minBitrate: configuration.minBitrate,
            maxBitrate: configuration.maxBitrate,
            initial: configuration.initialBitrate
        )
        encoder.setBitrate(bitrateController.current)
        status.bitrate = bitrateController.current
        status.clientName = hello.deviceName
        status.clientAddress = channel.remoteDescription
        status.clientEncrypted = channel.isEncrypted
        status.framesSent = 0
        status.lastError = nil

        let longEdge = min(configuration.maxStreamDimension, Int(max(hello.maxStreamWidth, hello.maxStreamHeight)))
        startCapture(maxDimension: max(longEdge, 320))
        publish()
    }

    private func startCapture(maxDimension: Int) {
        captureGeneration += 1
        let generation = captureGeneration
        let frameRate = configuration.frameRate
        enqueueCaptureOperation { [weak self] in
            guard let self else { return }
            do {
                let started = try await self.capturer.start(maxWidth: maxDimension, maxHeight: maxDimension, frameRate: frameRate)
                self.queue.async {
                    guard generation == self.captureGeneration, self.client != nil else { return }
                    self.injector.displayID = started.displayID
                    self.status.streamWidth = started.pixelWidth
                    self.status.streamHeight = started.pixelHeight
                    self.encoder.requestKeyframe()
                    self.sendHelloAck()
                    self.publish()
                }
            } catch {
                self.queue.async {
                    self.status.lastError = "Screen capture failed: \(error.localizedDescription)"
                    self.publish()
                }
            }
        }
    }

    /// Runs capture start/stop strictly in submission order; SCStream calls
    /// are async and would otherwise race when a client reconnects quickly.
    private func enqueueCaptureOperation(_ operation: @escaping () async -> Void) {
        let previous = captureChain
        captureChain = Task {
            await previous?.value
            await operation()
        }
    }

    private func sendHelloAck() {
        guard let client, status.streamWidth > 0 else { return }
        client.send(.helloAck(HelloAck(
            sessionID: sessionID,
            streamWidth: UInt16(clamping: status.streamWidth),
            streamHeight: UInt16(clamping: status.streamHeight),
            hostName: ProcessInfo.processInfo.hostName
        )))
    }

    private func disconnectClient(notify: Bool) {
        guard let client else { return }
        if notify { client.close(sending: .bye) } else { client.cancel() }
        self.client = nil
        captureGeneration += 1
        injector.reset()
        receiver.reset()
        let capturer = self.capturer
        enqueueCaptureOperation { await capturer.stop() }
        encoder.invalidate()
        status.clientName = nil
        status.clientAddress = nil
        status.clientEncrypted = false
        status.streamWidth = 0
        status.streamHeight = 0
        status.roundTripMillis = nil
    }

    // MARK: - Video

    private func send(_ output: HEVCEncoder.Output) {
        guard let client else { return }
        let frame = EncodedFrame(
            frameID: nextFrameID,
            isKeyframe: output.isKeyframe,
            timestampMicros: output.timestampMicros,
            data: output.data
        )
        nextFrameID &+= 1
        client.send(VideoFragmenter.fragment(frame).map { Message.videoFragment($0) })
        status.framesSent += 1
    }

    private func publish() {
        let snapshot = status
        onStatus?(snapshot)
    }
}
