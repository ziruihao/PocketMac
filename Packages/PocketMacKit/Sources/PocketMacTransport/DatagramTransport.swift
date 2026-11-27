#if canImport(Network)
import Foundation
import Network
import PocketMacProtocol

/// One plaintext UDP association between host and client carrying `Message`
/// datagrams. Only used for the manual-IP LAN debug mode.
public final class DatagramChannel: MessageChannel {
    public let connection: NWConnection
    public var onMessage: ((Message) -> Void)?
    public var onClose: ((String) -> Void)?
    public let isEncrypted = false

    private let queue: DispatchQueue

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public convenience init(host: String, port: UInt16, queue: DispatchQueue) {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(rawValue: PocketMacWire.defaultPort)!
        )
        self.init(connection: NWConnection(to: endpoint, using: DatagramChannel.parameters()), queue: queue)
    }

    public static func parameters() -> NWParameters {
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVideo
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    public var remoteDescription: String {
        "\(connection.endpoint)"
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case let .failed(error) = state {
                let onClose = self.onClose
                self.onClose = nil
                onClose?("Connection failed: \(error)")
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    public func send(_ message: Message) {
        connection.send(content: message.encode(), completion: .idempotent)
    }

    /// Sends several datagrams with a single wakeup of the network stack.
    public func send(_ messages: [Message]) {
        connection.batch {
            for message in messages {
                connection.send(content: message.encode(), completion: .idempotent)
            }
        }
    }

    public func cancel() {
        connection.stateUpdateHandler = nil
        onClose = nil
        connection.cancel()
    }

    /// Sends a final message, then cancels once it has left (or after a short
    /// grace period if the connection never became ready).
    public func close(sending message: Message) {
        connection.stateUpdateHandler = nil
        onMessage = nil
        onClose = nil
        let connection = self.connection
        connection.send(content: message.encode(), completion: .contentProcessed { _ in
            connection.cancel()
        })
        queue.asyncAfter(deadline: .now() + 0.5) {
            connection.cancel()
        }
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty, let message = try? Message.decode(data) {
                self.onMessage?(message)
            }
            switch self.connection.state {
            case .cancelled, .failed:
                return
            default:
                if error == nil {
                    self.receiveNext()
                } else {
                    // Transient errors such as ICMP port-unreachable before the
                    // peer is listening; keep the receive loop alive.
                    self.queue.asyncAfter(deadline: .now() + 0.1) { self.receiveNext() }
                }
            }
        }
    }
}

/// Accepts UDP associations on a fixed port; each remote endpoint becomes a channel.
public final class DatagramListener {
    public var onNewChannel: ((DatagramChannel) -> Void)?
    public var onStateChange: ((NWListener.State) -> Void)?

    private let listener: NWListener
    private let queue: DispatchQueue

    public init(port: UInt16, queue: DispatchQueue) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NWError.posix(.EINVAL)
        }
        self.listener = try NWListener(using: DatagramChannel.parameters(), on: nwPort)
        self.queue = queue
    }

    public func start() {
        listener.stateUpdateHandler = { [weak self] state in
            self?.onStateChange?(state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.onNewChannel?(DatagramChannel(connection: connection, queue: self.queue))
        }
        listener.start(queue: queue)
    }

    public func cancel() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
    }
}
#endif
