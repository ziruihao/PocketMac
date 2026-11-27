import Dispatch
import Foundation
import PocketMacCrypto
import PocketMacProtocol

public enum SecureChannelError: Error, CustomStringConvertible {
    case handshakeTimedOut
    case pathFailed(String)
    case closed

    public var description: String {
        switch self {
        case .handshakeTimedOut: return "The encrypted handshake timed out."
        case let .pathFailed(reason): return reason
        case .closed: return "The connection was closed."
        }
    }
}

/// End-to-end encrypted `MessageChannel` over the path an `IceAgent` selected.
///
/// Runs a Noise KK handshake with the paired device's static key, then seals
/// every `Message` (video, input, control) into an authenticated datagram.
/// TURN relays only ever see ciphertext. Call methods on `queue`.
public final class SecureChannel: MessageChannel {
    public enum Role {
        case initiator
        case responder
    }

    public var onMessage: ((Message) -> Void)?
    public var onClose: ((String) -> Void)?
    public let isEncrypted = true

    public var remoteDescription: String {
        agent.selectedPath.map { "\($0), encrypted" } ?? "connecting"
    }

    public var path: IceAgent.SelectedPath? { agent.selectedPath }

    private let agent: IceAgent
    private let queue: DispatchQueue
    private let initiator: SecureLinkInitiator?
    private let responder: SecureLinkResponder?
    private var session: SecureSession?
    private var handshakeCompletion: ((Error?) -> Void)?
    private var timer: DispatchSourceTimer?
    private var finished = false

    public init(agent: IceAgent, role: Role, localKey: DeviceKeyPair, remoteKey: DevicePublicKey, prologue: Data, queue: DispatchQueue) throws {
        self.agent = agent
        self.queue = queue
        switch role {
        case .initiator:
            initiator = try SecureLinkInitiator(localKey: localKey, remoteKey: remoteKey, prologue: prologue)
            responder = nil
        case .responder:
            initiator = nil
            responder = SecureLinkResponder(localKey: localKey, remoteKey: remoteKey, prologue: prologue)
        }
        agent.onData = { [weak self] data in self?.receive(data) }
        agent.onStateChange = { [weak self] state in
            if case let .failed(reason) = state { self?.fail(reason) }
        }
    }

    /// Completes once both sides hold transport keys. The initiator retransmits
    /// its handshake packet until the response arrives.
    public func handshake(timeout: TimeInterval = 10, completion: @escaping (Error?) -> Void) {
        guard !finished else {
            completion(SecureChannelError.closed)
            return
        }
        if session != nil {
            completion(nil)
            return
        }
        handshakeCompletion = completion
        let deadline = DispatchTime.now() + timeout
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if DispatchTime.now() > deadline {
                self.finishHandshake(SecureChannelError.handshakeTimedOut)
                self.cancel()
                return
            }
            if let initiator = self.initiator, self.session == nil {
                self.agent.send(initiator.initiationPacket)
            }
        }
        timer.resume()
        self.timer = timer
    }

    public func start() {}

    public func send(_ message: Message) {
        guard let packet = try? session?.seal(message.encode()) else { return }
        agent.send(packet)
    }

    public func send(_ messages: [Message]) {
        for message in messages { send(message) }
    }

    public func cancel() {
        guard !finished else { return }
        finished = true
        teardown()
    }

    public func close(sending message: Message) {
        guard !finished else { return }
        send(message)
        finished = true
        onMessage = nil
        queue.asyncAfter(deadline: .now() + 0.2) { [self] in teardown() }
    }

    private func teardown() {
        timer?.cancel()
        timer = nil
        onMessage = nil
        onClose = nil
        agent.onData = nil
        agent.onStateChange = nil
        agent.close()
        finishHandshake(SecureChannelError.closed)
    }

    private func fail(_ reason: String) {
        guard !finished else { return }
        finished = true
        let onClose = self.onClose
        finishHandshake(SecureChannelError.pathFailed(reason))
        teardown()
        onClose?(reason)
    }

    private func finishHandshake(_ error: Error?) {
        guard let completion = handshakeCompletion else { return }
        handshakeCompletion = nil
        timer?.cancel()
        timer = nil
        completion(error)
    }

    private func receive(_ data: Data) {
        switch SecurePacketType.of(data) {
        case .handshakeInitiation:
            guard let responder, let accepted = try? responder.handleInitiation(data) else { return }
            agent.send(accepted.response)
            if let newSession = accepted.newSession {
                session = newSession
                finishHandshake(nil)
            }
        case .handshakeResponse:
            guard let initiator, session == nil, let newSession = try? initiator.handleResponse(data) else { return }
            session = newSession
            finishHandshake(nil)
        case .transport:
            guard let plaintext = try? session?.open(data), let message = try? Message.decode(plaintext) else { return }
            onMessage?(message)
        case nil:
            break
        }
    }
}
