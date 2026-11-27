import Dispatch
import Foundation
import PocketMacCrypto

public enum RemoteConnectError: Error, CustomStringConvertible, Equatable {
    case signalingFailed(String)
    case noAnswer
    case rejected(String)
    case connectionFailed(String)
    case cancelled

    public var description: String {
        switch self {
        case let .signalingFailed(reason):
            return "Could not reach iCloud: \(reason)"
        case .noAnswer:
            return "Your Mac didn't answer. Check that PocketMac is running on it and that both devices use the same iCloud account."
        case let .rejected(reason):
            return "Your Mac declined the connection: \(reason)"
        case let .connectionFailed(reason):
            return reason
        case .cancelled:
            return "Cancelled."
        }
    }
}

/// Binds the Noise handshake to one signaling exchange, so a handshake
/// packet from another session (or a replay) cannot complete.
func sessionPrologue(session: UUID, offer: IceParameters, answer: IceParameters) -> Data {
    Data("PocketMac/1|\(session.uuidString)|\(offer.ufrag)|\(answer.ufrag)".utf8)
}

public struct RemoteConnectTimeouts {
    public var answer: TimeInterval = 25
    public var handshake: TimeInterval = 25
    public var answerPollInterval: TimeInterval = 1

    public init() {}
}

/// Phone side: offer → answer through signaling, ICE checks, then Noise.
public final class RemoteSessionInitiator {
    public enum Progress: Equatable {
        case gathering
        case waitingForAnswer
        case connecting
    }

    public var onProgress: ((Progress) -> Void)?

    private let identity: LocalIdentity
    private let host: PeerDevice
    private let signaling: SignalingTransport
    private let servers: IceServerProvider
    private let options: IceAgent.Options
    private let timeouts: RemoteConnectTimeouts
    private let queue: DispatchQueue
    private let session = UUID()
    private var agent: IceAgent?
    private var channel: SecureChannel?
    private var pollTimer: DispatchSourceTimer?
    private var completion: ((Result<SecureChannel, RemoteConnectError>) -> Void)?
    private var answered = false

    public init(identity: LocalIdentity, host: PeerDevice, signaling: SignalingTransport, servers: IceServerProvider,
                options: IceAgent.Options = IceAgent.Options(), timeouts: RemoteConnectTimeouts = RemoteConnectTimeouts(),
                queue: DispatchQueue) {
        self.identity = identity
        self.host = host
        self.signaling = signaling
        self.servers = servers
        self.options = options
        self.timeouts = timeouts
        self.queue = queue
    }

    /// The completion runs on `queue`. On success the caller owns the channel.
    public func start(completion: @escaping (Result<SecureChannel, RemoteConnectError>) -> Void) {
        queue.async { [self] in
            self.completion = completion
            progress(.gathering)
            servers.iceServers { [weak self] servers in
                self?.queue.async { self?.gather(with: servers) }
            }
        }
    }

    public func cancel() {
        queue.async { [self] in finish(.failure(.cancelled)) }
    }

    private func gather(with servers: IceServers) {
        guard completion != nil else { return }
        let agent: IceAgent
        do {
            agent = try IceAgent(role: .controlling, servers: servers, options: options, queue: queue)
        } catch {
            finish(.failure(.connectionFailed("Could not open a UDP socket: \(error)")))
            return
        }
        self.agent = agent
        agent.gather { [weak self] candidates in
            self?.sendOffer(candidates: candidates)
        }
    }

    private func sendOffer(candidates: [IceCandidate]) {
        guard completion != nil, let agent else { return }
        signaling.addHandler(id: session) { [weak self] envelope in
            self?.queue.async { self?.handle(envelope) }
        }
        let offer = SignalEnvelope(session: session, kind: .offer, sender: identity.deviceID, recipient: host.id,
                                   ice: agent.localParameters, candidates: candidates)
        signaling.send(offer) { [weak self] error in
            guard let error else { return }
            self?.queue.async { self?.finish(.failure(.signalingFailed("\(error)"))) }
        }
        progress(.waitingForAnswer)

        let deadline = DispatchTime.now() + timeouts.answer
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeouts.answerPollInterval, repeating: timeouts.answerPollInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.answered else { return }
            if DispatchTime.now() > deadline {
                self.finish(.failure(.noAnswer))
            } else {
                self.signaling.pollSoon()
            }
        }
        timer.resume()
        pollTimer = timer
    }

    private func handle(_ envelope: SignalEnvelope) {
        guard completion != nil, !answered, let agent, envelope.session == session,
              envelope.sender == host.id, envelope.recipient == identity.deviceID else { return }
        switch envelope.kind {
        case .reject:
            finish(.failure(.rejected(envelope.reason ?? "unknown reason")))
        case .answer:
            guard let ice = envelope.ice else { return }
            answered = true
            pollTimer?.cancel()
            pollTimer = nil
            signaling.removeHandler(id: session)
            progress(.connecting)
            do {
                let channel = try SecureChannel(
                    agent: agent, role: .initiator, localKey: identity.keyPair, remoteKey: host.publicKey,
                    prologue: sessionPrologue(session: session, offer: agent.localParameters, answer: ice), queue: queue
                )
                self.channel = channel
                agent.setRemote(parameters: ice, candidates: envelope.candidates)
                channel.handshake(timeout: timeouts.handshake) { [weak self] error in
                    guard let self else { return }
                    if let error {
                        self.finish(.failure(.connectionFailed("\(error)")))
                    } else {
                        self.finish(.success(channel))
                    }
                }
            } catch {
                finish(.failure(.connectionFailed("\(error)")))
            }
        case .offer:
            break
        }
    }

    private func progress(_ value: Progress) {
        onProgress?(value)
    }

    private func finish(_ result: Result<SecureChannel, RemoteConnectError>) {
        guard let completion else { return }
        self.completion = nil
        pollTimer?.cancel()
        pollTimer = nil
        signaling.removeHandler(id: session)
        if case .failure = result {
            if let channel { channel.cancel() } else { agent?.close() }
        }
        channel = nil
        agent = nil
        completion(result)
    }
}

/// Mac side: answers offers from devices in the registry and hands each
/// authenticated channel to `onChannel`.
public final class RemoteSessionResponder {
    public var onChannel: ((SecureChannel, PeerDevice) -> Void)?
    public var onLog: ((String) -> Void)?

    private let identity: LocalIdentity
    private let signaling: SignalingTransport
    private let directory: PeerDirectory
    private let servers: IceServerProvider
    private let options: IceAgent.Options
    private let timeouts: RemoteConnectTimeouts
    private let queue: DispatchQueue
    private let handlerID = UUID()
    private var pending: [String: (session: UUID, channel: SecureChannel?)] = [:]
    private var seenSessions: Set<UUID> = []

    /// Offers older than this are ignored (the phone has given up on them).
    public static let maxOfferAge: TimeInterval = 60

    public init(identity: LocalIdentity, signaling: SignalingTransport, directory: PeerDirectory, servers: IceServerProvider,
                options: IceAgent.Options = IceAgent.Options(), timeouts: RemoteConnectTimeouts = RemoteConnectTimeouts(),
                queue: DispatchQueue) {
        self.identity = identity
        self.signaling = signaling
        self.directory = directory
        self.servers = servers
        self.options = options
        self.timeouts = timeouts
        self.queue = queue
    }

    public func start() {
        signaling.addHandler(id: handlerID) { [weak self] envelope in
            self?.queue.async { self?.handleOffer(envelope) }
        }
    }

    public func stop() {
        signaling.removeHandler(id: handlerID)
        queue.async { [self] in
            for entry in pending.values { entry.channel?.cancel() }
            pending.removeAll()
        }
    }

    private func handleOffer(_ offer: SignalEnvelope) {
        guard offer.kind == .offer, offer.recipient == identity.deviceID, let ice = offer.ice,
              !seenSessions.contains(offer.session) else { return }
        guard abs(offer.createdAt.timeIntervalSinceNow) < Self.maxOfferAge else {
            onLog?("Ignored a stale connection request")
            return
        }
        seenSessions.insert(offer.session)
        pending[offer.sender]?.channel?.cancel()
        pending[offer.sender] = (offer.session, nil)

        directory.peer(id: offer.sender) { [weak self] peer in
            self?.queue.async {
                guard let self, self.pending[offer.sender]?.session == offer.session else { return }
                guard let peer, peer.platform == .phone else {
                    self.pending[offer.sender] = nil
                    self.onLog?("Rejected a connection from a device that is not in this iCloud account's registry")
                    self.reply(to: offer, kind: .reject, reason: "This device is not paired with the Mac.")
                    return
                }
                self.servers.iceServers { servers in
                    self.queue.async { self.answer(offer, ice: ice, from: peer, servers: servers) }
                }
            }
        }
    }

    private func answer(_ offer: SignalEnvelope, ice: IceParameters, from peer: PeerDevice, servers: IceServers) {
        guard pending[peer.id]?.session == offer.session else { return }
        let agent: IceAgent
        let channel: SecureChannel
        do {
            agent = try IceAgent(role: .controlled, servers: servers, options: options, queue: queue)
            channel = try SecureChannel(
                agent: agent, role: .responder, localKey: identity.keyPair, remoteKey: peer.publicKey,
                prologue: sessionPrologue(session: offer.session, offer: ice, answer: agent.localParameters), queue: queue
            )
        } catch {
            pending[peer.id] = nil
            reply(to: offer, kind: .reject, reason: "The Mac could not open a network socket.")
            return
        }
        pending[peer.id] = (offer.session, channel)
        onLog?("Connection request from \(peer.name)")

        agent.gather { [weak self] candidates in
            guard let self, self.pending[peer.id]?.session == offer.session else { return }
            self.reply(to: offer, kind: .answer, ice: agent.localParameters, candidates: candidates)
            agent.setRemote(parameters: ice, candidates: offer.candidates)
            channel.handshake(timeout: self.timeouts.handshake) { error in
                guard self.pending[peer.id]?.session == offer.session else { return }
                self.pending[peer.id] = nil
                if let error {
                    self.onLog?("Connection from \(peer.name) failed: \(error)")
                    channel.cancel()
                } else {
                    self.onChannel?(channel, peer)
                }
            }
        }
    }

    private func reply(to offer: SignalEnvelope, kind: SignalEnvelope.Kind, ice: IceParameters? = nil,
                       candidates: [IceCandidate] = [], reason: String? = nil) {
        let envelope = SignalEnvelope(session: offer.session, kind: kind, sender: identity.deviceID, recipient: offer.sender,
                                      ice: ice, candidates: candidates, reason: reason)
        signaling.send(envelope) { [weak self] error in
            if let error { self?.onLog?("Could not send \(kind.rawValue): \(error)") }
        }
    }
}
