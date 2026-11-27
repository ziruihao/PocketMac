import Foundation

/// One TURN (RFC 8656) allocation over UDP with long-term credentials.
///
/// Every peer gets a channel binding, which also installs the permission
/// that lets the peer's packets through the relay. Until a binding is
/// confirmed, data goes out as Send indications. Not thread-safe: all calls
/// and callbacks happen on the owning agent's queue.
final class TurnAllocation {
    enum State: Equatable {
        case idle
        case allocating
        case allocated(relayed: SocketAddress, mapped: SocketAddress?)
        case failed(String)
    }

    let server: SocketAddress
    private let username: String
    private let password: String
    private let transmit: (Data) -> Void

    private(set) var state: State = .idle
    var onStateChange: ((State) -> Void)?
    var onPeerData: ((Data, SocketAddress) -> Void)?

    private var realm: String?
    private var nonce: String?
    private var key: Data?
    private var lifetime: TimeInterval = 600
    private var allocatedAt: TimeInterval = 0
    private var lastRefresh: TimeInterval = 0

    private struct Transaction {
        var message: StunMessage
        var authenticated: Bool
        var attempts: Int
        var nextSend: TimeInterval
        var peer: SocketAddress?
    }

    private var transactions: [Data: Transaction] = [:]
    private var nextChannel: UInt16 = 0x4000
    private var channelByPeer: [SocketAddress: UInt16] = [:]
    private var peerByChannel: [UInt16: SocketAddress] = [:]
    private var confirmedChannels: Set<UInt16> = []
    private var channelBoundAt: [UInt16: TimeInterval] = [:]

    static let maxAttempts = 7
    static let initialRTO: TimeInterval = 0.25
    /// Channel bindings last 10 minutes and permissions 5; rebinding refreshes both.
    static let channelRefreshInterval: TimeInterval = 240

    init(server: SocketAddress, username: String, password: String, transmit: @escaping (Data) -> Void) {
        self.server = server
        self.username = username
        self.password = password
        self.transmit = transmit
    }

    var relayedAddress: SocketAddress? {
        if case let .allocated(relayed, _) = state { return relayed }
        return nil
    }

    func start(now: TimeInterval) {
        guard state == .idle else { return }
        setState(.allocating)
        var request = StunMessage(type: StunMessage.MessageType.allocateRequest)
        request.add(StunMessage.Attribute.requestedTransport, Data([17, 0, 0, 0]))
        begin(request, authenticated: false, now: now)
    }

    /// Releases the allocation (best effort).
    func close(now: TimeInterval) {
        if case .allocated = state {
            var refresh = StunMessage(type: StunMessage.MessageType.refreshRequest)
            refresh.add(StunMessage.Attribute.lifetime, uint32: 0)
            transmit(signed(refresh))
        }
        transactions.removeAll()
        setState(.failed("closed"))
    }

    // MARK: Data path

    func addPeer(_ peer: SocketAddress, now: TimeInterval) {
        guard case .allocated = state, channelByPeer[peer] == nil, nextChannel <= 0x4FFF else { return }
        let channel = nextChannel
        nextChannel += 1
        channelByPeer[peer] = channel
        peerByChannel[channel] = peer
        bindChannel(channel, peer: peer, now: now)
    }

    func send(_ payload: Data, to peer: SocketAddress, now: TimeInterval) {
        guard case .allocated = state else { return }
        if channelByPeer[peer] == nil { addPeer(peer, now: now) }
        if let channel = channelByPeer[peer], confirmedChannels.contains(channel) {
            var packet = Data(capacity: 4 + payload.count)
            packet.append(UInt8(channel >> 8))
            packet.append(UInt8(channel & 0xFF))
            packet.append(UInt8(payload.count >> 8))
            packet.append(UInt8(payload.count & 0xFF))
            packet.append(payload)
            transmit(packet)
        } else {
            var indication = StunMessage(type: StunMessage.MessageType.sendIndication)
            indication.addXorAddress(StunMessage.Attribute.xorPeerAddress, peer)
            indication.add(StunMessage.Attribute.data, payload)
            transmit(indication.encode())
        }
    }

    /// Handles a datagram that arrived from the TURN server.
    func handle(_ data: Data, now: TimeInterval) {
        guard let first = data.first else { return }
        if first >= 0x40 && first <= 0x4F {
            handleChannelData(data)
            return
        }
        guard let message = try? StunMessage.decode(data) else { return }
        if message.type == StunMessage.MessageType.dataIndication {
            if let peer = message.xorAddress(StunMessage.Attribute.xorPeerAddress), let payload = message.attribute(StunMessage.Attribute.data) {
                onPeerData?(payload, peer)
            }
            return
        }
        guard StunMessage.MessageType.isResponse(message.type),
              let transaction = transactions.removeValue(forKey: message.transactionID) else { return }
        if transaction.authenticated, let key, StunMessage.hasIntegrity(data), !StunMessage.verifyIntegrity(data, key: key) {
            transactions[message.transactionID] = transaction
            return
        }
        if StunMessage.MessageType.isSuccess(message.type) {
            handleSuccess(message, transaction: transaction, now: now)
        } else {
            handleError(message, transaction: transaction, now: now)
        }
    }

    private func handleChannelData(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return }
        let channel = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let length = Int(bytes[2]) << 8 | Int(bytes[3])
        guard 4 + length <= bytes.count, let peer = peerByChannel[channel] else { return }
        onPeerData?(Data(bytes[4..<(4 + length)]), peer)
    }

    private func handleSuccess(_ message: StunMessage, transaction: Transaction, now: TimeInterval) {
        switch StunMessage.MessageType.requestMethod(of: message.type) {
        case StunMessage.MessageType.allocateRequest:
            guard let relayed = message.xorAddress(StunMessage.Attribute.xorRelayedAddress) else {
                setState(.failed("Allocate success without a relayed address"))
                return
            }
            if let seconds = message.uint32(StunMessage.Attribute.lifetime) { lifetime = TimeInterval(seconds) }
            allocatedAt = now
            lastRefresh = now
            setState(.allocated(relayed: relayed, mapped: message.xorAddress(StunMessage.Attribute.xorMappedAddress)))
        case StunMessage.MessageType.refreshRequest:
            if let seconds = message.uint32(StunMessage.Attribute.lifetime), seconds > 0 { lifetime = TimeInterval(seconds) }
        case StunMessage.MessageType.channelBindRequest:
            if let peer = transaction.peer, let channel = channelByPeer[peer] {
                confirmedChannels.insert(channel)
            }
        default:
            break
        }
    }

    private func handleError(_ message: StunMessage, transaction: Transaction, now: TimeInterval) {
        let code = message.errorCode ?? 0
        // 401 on the first request carries the realm and nonce; 438 means the nonce rotated.
        if code == 401 && !transaction.authenticated || code == 438 {
            if let realm = message.string(StunMessage.Attribute.realm) {
                self.realm = realm
                key = StunMessage.longTermKey(username: username, realm: realm, password: password)
            }
            nonce = message.string(StunMessage.Attribute.nonce) ?? nonce
            guard realm != nil, nonce != nil else {
                setState(.failed("TURN challenge without realm or nonce"))
                return
            }
            var retry = StunMessage(type: transaction.message.type)
            retry.attributes = transaction.message.attributes
            begin(retry, authenticated: true, now: now, peer: transaction.peer)
            return
        }
        let reason = "TURN error \(code)"
        switch StunMessage.MessageType.requestMethod(of: message.type) {
        case StunMessage.MessageType.allocateRequest:
            setState(.failed(code == 401 ? "TURN credentials rejected" : reason))
        case StunMessage.MessageType.channelBindRequest:
            if let peer = transaction.peer, let channel = channelByPeer.removeValue(forKey: peer) {
                peerByChannel[channel] = nil
            }
        default:
            break
        }
    }

    // MARK: Timers

    func tick(now: TimeInterval) {
        for (id, var transaction) in transactions where now >= transaction.nextSend {
            if transaction.attempts >= Self.maxAttempts {
                transactions[id] = nil
                if StunMessage.MessageType.requestMethod(of: transaction.message.type) == StunMessage.MessageType.allocateRequest {
                    setState(.failed("TURN server did not answer"))
                }
                continue
            }
            send(&transaction, now: now)
            transactions[id] = transaction
        }

        guard case .allocated = state else { return }
        if now - lastRefresh > max(lifetime - 60, lifetime / 2) {
            lastRefresh = now
            var refresh = StunMessage(type: StunMessage.MessageType.refreshRequest)
            refresh.add(StunMessage.Attribute.lifetime, uint32: 600)
            begin(refresh, authenticated: true, now: now)
        }
        for (channel, boundAt) in channelBoundAt where now - boundAt > Self.channelRefreshInterval {
            if let peer = peerByChannel[channel] { bindChannel(channel, peer: peer, now: now) }
        }
    }

    // MARK: Transactions

    private func bindChannel(_ channel: UInt16, peer: SocketAddress, now: TimeInterval) {
        channelBoundAt[channel] = now
        var request = StunMessage(type: StunMessage.MessageType.channelBindRequest)
        request.add(StunMessage.Attribute.channelNumber, Data([UInt8(channel >> 8), UInt8(channel & 0xFF), 0, 0]))
        request.addXorAddress(StunMessage.Attribute.xorPeerAddress, peer)
        begin(request, authenticated: true, now: now, peer: peer)
    }

    private func begin(_ message: StunMessage, authenticated: Bool, now: TimeInterval, peer: SocketAddress? = nil) {
        var transaction = Transaction(message: message, authenticated: authenticated, attempts: 0, nextSend: now, peer: peer)
        send(&transaction, now: now)
        transactions[message.transactionID] = transaction
    }

    private func send(_ transaction: inout Transaction, now: TimeInterval) {
        transmit(transaction.authenticated ? signed(transaction.message) : transaction.message.encode())
        transaction.nextSend = now + Self.initialRTO * pow(2, Double(min(transaction.attempts, 4)))
        transaction.attempts += 1
    }

    private func signed(_ message: StunMessage) -> Data {
        var message = message
        message.attributes.removeAll {
            [StunMessage.Attribute.username, StunMessage.Attribute.realm, StunMessage.Attribute.nonce].contains($0.type)
        }
        message.add(StunMessage.Attribute.username, string: username)
        if let realm { message.add(StunMessage.Attribute.realm, string: realm) }
        if let nonce { message.add(StunMessage.Attribute.nonce, string: nonce) }
        return message.encode(integrityKey: key, fingerprint: true)
    }

    private func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        onStateChange?(newState)
    }
}
