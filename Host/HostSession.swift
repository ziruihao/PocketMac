import ApplicationServices
import CoreGraphics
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
        var virtualDisplayID: CGDirectDisplayID?
        var displayGeneration = 0
        var displayDescription: String?
        var lastError: String?
    }

    enum DisplayMode: Equatable {
        /// A display sized to the phone's desktop area, created per client.
        case virtualDisplay
        case mirrorMainDisplay
    }

    struct Configuration {
        /// Long-edge cap when mirroring the main display.
        var maxStreamDimension = 1920
        /// Long-edge cap for the virtual display; covers a Pro Max in landscape at native pixels.
        var maxVirtualDisplayDimension = 2880
        /// Wait for rotation updates to settle before rebuilding the display.
        var viewportSettleSeconds = 0.15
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
    private let focusMonitor = TextInputFocusMonitor()
    private var textInputFocused = false
    private var textFocusGeneration: UInt32 = 0
    private var lastFocusSentMicros: UInt64 = 0
    /// Touched only on the main thread, from capture operations.
    private let virtualDisplay = VirtualDisplayController()

    private var displayMode: DisplayMode
    /// Set when the virtual display fails for the current client, so it mirrors until it reconnects.
    private var virtualDisplayFailed = false
    private var viewport: Viewport?
    private var appliedViewportRevision: UInt16 = 0
    private var clientLongEdge = 0
    private var pendingViewportApply: DispatchWorkItem?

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

    init(configuration: Configuration = Configuration(), displayMode: DisplayMode = .virtualDisplay) {
        self.configuration = configuration
        self.displayMode = displayMode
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
        virtualDisplay.onTerminated = { [weak self] in
            self?.queue.async {
                guard let self, self.client != nil else { return }
                self.virtualDisplayFailed = true
                self.status.lastError = "macOS removed the virtual display; mirroring the main display instead."
                self.startCapture()
                self.publish()
            }
        }
        focusMonitor.onChange = { [weak self] focused, generation, editable in
            self?.queue.async { self?.setTextInputFocus(focused, generation: generation, editable: editable) }
        }
        if Thread.isMainThread {
            focusMonitor.start()
        } else {
            DispatchQueue.main.async { [weak self] in self?.focusMonitor.start() }
        }
    }

    /// Takes effect immediately for a connected client.
    func setDisplayMode(_ mode: DisplayMode) {
        queue.async { [self] in
            guard mode != displayMode else { return }
            displayMode = mode
            virtualDisplayFailed = false
            if client != nil { startCapture() }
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
        DispatchQueue.main.async { [self] in focusMonitor.stop() }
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
        injector.closeStaleGestures(nowMicros: now)
        if client != nil, now &- lastFocusSentMicros > 1_000_000 {
            sendTextInputFocus()
        }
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
                let couldClear = injector.recent != nil
                for event in receiver.receive(sequence: sequence, event: envelope.event) {
                    injector.handle(event)
                }
                if couldClear != (injector.recent != nil) { sendTextInputFocus() }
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
        case let .viewport(update):
            receive(update)
        case .bye:
            disconnectClient(notify: false)
            publish()
        case .hello, .helloAck, .videoFragment, .inputAck, .pong, .textInputFocus:
            break
        }
    }

    private var usesVirtualDisplay: Bool {
        displayMode == .virtualDisplay && !virtualDisplayFailed && VirtualDisplayController.isSupported
    }

    private func receive(_ update: Viewport) {
        guard let current = viewport, update.isNewer(than: current) else {
            // A retransmit: the ack it is waiting for may have been lost.
            sendHelloAck()
            return
        }
        viewport = update
        guard usesVirtualDisplay, !update.sameGeometry(as: current) else {
            markApplied(update.revision)
            sendHelloAck()
            return
        }
        pendingViewportApply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingViewportApply = nil
            self?.startCapture()
        }
        pendingViewportApply = work
        queue.asyncAfter(deadline: .now() + configuration.viewportSettleSeconds, execute: work)
    }

    private func markApplied(_ revision: UInt16) {
        if Int16(bitPattern: revision &- appliedViewportRevision) > 0 {
            appliedViewportRevision = revision
        }
    }

    private func accept(_ channel: MessageChannel, hello: Hello) {
        lastHeardMicros = MonotonicClock.nowMicros()
        guard channel !== client else {
            // The client retransmits hello until it sees an ack.
            sendHelloAck()
            sendTextInputFocus()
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

        clientLongEdge = Int(max(hello.maxStreamWidth, hello.maxStreamHeight))
        viewport = hello.viewport
        appliedViewportRevision = hello.viewport.revision
        virtualDisplayFailed = false
        startCapture()
        sendTextInputFocus()
        publish()
    }

    private func setTextInputFocus(_ focused: Bool, generation: UInt32, editable: AXUIElement?) {
        injector.updateFocus(editable, generation: generation)
        textInputFocused = focused
        textFocusGeneration = generation
        sendTextInputFocus()
    }

    private func sendTextInputFocus() {
        guard let client else { return }
        client.send(.textInputFocus(focused: textInputFocused, generation: textFocusGeneration,
                                    tools: injector.editable != nil, canClear: injector.recent != nil))
        lastFocusSentMicros = MonotonicClock.nowMicros()
    }

    /// (Re)starts capture for the current client: on a virtual display sized
    /// to its viewport, or on the main display when mirroring or when the
    /// virtual display cannot be created.
    private func startCapture() {
        guard let viewport else { return }
        pendingViewportApply?.cancel()
        pendingViewportApply = nil
        captureGeneration += 1
        let generation = captureGeneration
        let frameRate = configuration.frameRate
        let revision = viewport.revision
        let capturer = self.capturer
        let virtualDisplay = self.virtualDisplay
        let mirrorEdge = max(min(configuration.maxStreamDimension, clientLongEdge), 320)
        let virtualSize = usesVirtualDisplay
            ? VirtualDisplayGeometry.size(for: viewport, maxPixelDimension: configuration.maxVirtualDisplayDimension)
            : nil
        // Room for the phone's full screen in either orientation, so rotating resizes in place.
        let capacity = min(clientLongEdge, configuration.maxVirtualDisplayDimension)

        enqueueCaptureOperation { [weak self] in
            await capturer.stop()
            var started: ScreenCapturer.Started?
            var description = "Mirroring main display"
            var fallbackReason: String?
            if let size = virtualSize {
                do {
                    let id = try await MainActor.run {
                        try virtualDisplay.configure(size, capacity: capacity, refreshRate: frameRate)
                    }
                    started = try await capturer.start(
                        .virtualDisplay(id, size),
                        maxWidth: size.pixelWidth,
                        maxHeight: size.pixelHeight,
                        frameRate: frameRate
                    )
                    description = "Virtual display"
                } catch {
                    fallbackReason = error.localizedDescription
                }
            }
            do {
                if started == nil {
                    await MainActor.run { virtualDisplay.tearDown() }
                    started = try await capturer.start(.mainDisplay, maxWidth: mirrorEdge, maxHeight: mirrorEdge, frameRate: frameRate)
                }
            } catch {
                self?.queue.async {
                    self?.status.lastError = "Screen capture failed: \(error.localizedDescription)"
                    self?.publish()
                }
                return
            }
            guard let result = started else { return }
            let shownDescription = description
            let failure = fallbackReason
            let activeVirtualID = virtualSize != nil && failure == nil ? result.displayID : nil
            self?.queue.async {
                guard let self, generation == self.captureGeneration, self.client != nil else { return }
                if let failure {
                    self.virtualDisplayFailed = true
                    self.status.lastError = "Virtual display failed (\(failure)); mirroring the main display."
                }
                let movedDisplay = self.injector.displayID != result.displayID
                self.injector.displayID = result.displayID
                if movedDisplay { self.injector.centerCursor() }
                self.status.streamWidth = result.pixelWidth
                self.status.streamHeight = result.pixelHeight
                self.status.virtualDisplayID = activeVirtualID
                self.status.displayGeneration = generation
                self.status.displayDescription = shownDescription
                self.markApplied(revision)
                self.encoder.requestKeyframe()
                self.sendHelloAck()
                self.publish()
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
            viewportRevision: appliedViewportRevision,
            hostName: ProcessInfo.processInfo.hostName
        )))
    }

    private func disconnectClient(notify: Bool) {
        guard let client else { return }
        if notify { client.close(sending: .bye) } else { client.cancel() }
        self.client = nil
        captureGeneration += 1
        pendingViewportApply?.cancel()
        pendingViewportApply = nil
        viewport = nil
        injector.reset()
        injector.displayID = CGMainDisplayID()
        receiver.reset()
        let capturer = self.capturer
        let virtualDisplay = self.virtualDisplay
        enqueueCaptureOperation {
            await capturer.stop()
            await MainActor.run { virtualDisplay.tearDown() }
        }
        encoder.invalidate()
        status.clientName = nil
        status.clientAddress = nil
        status.clientEncrypted = false
        status.streamWidth = 0
        status.streamHeight = 0
        status.roundTripMillis = nil
        status.virtualDisplayID = nil
        status.displayDescription = nil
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
