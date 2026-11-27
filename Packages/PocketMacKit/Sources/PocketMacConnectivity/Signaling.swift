import Foundation
import PocketMacCrypto

/// A device in the user's paired-device registry (one iCloud account).
public struct PeerDevice: Codable, Hashable, Identifiable {
    public enum Platform: String, Codable {
        case mac
        case phone
    }

    public var id: String
    public var name: String
    public var platform: Platform
    public var publicKey: DevicePublicKey
    public var lastSeen: Date?

    public init(id: String, name: String, platform: Platform, publicKey: DevicePublicKey, lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.publicKey = publicKey
        self.lastSeen = lastSeen
    }
}

/// This device's identity: a stable ID plus its private key (never uploaded).
public struct LocalIdentity {
    public let deviceID: String
    public let keyPair: DeviceKeyPair
    public var name: String
    public var platform: PeerDevice.Platform

    public init(deviceID: String, keyPair: DeviceKeyPair, name: String, platform: PeerDevice.Platform) {
        self.deviceID = deviceID
        self.keyPair = keyPair
        self.name = name
        self.platform = platform
    }

    public var asPeer: PeerDevice {
        PeerDevice(id: deviceID, name: name, platform: platform, publicKey: keyPair.publicKey, lastSeen: Date())
    }
}

/// One signaling message. Offers and answers carry the full ICE description.
public struct SignalEnvelope: Codable, Equatable {
    public enum Kind: String, Codable {
        case offer
        case answer
        case reject
    }

    public var session: UUID
    public var kind: Kind
    public var sender: String
    public var recipient: String
    public var createdAt: Date
    public var ice: IceParameters?
    public var candidates: [IceCandidate]
    public var reason: String?

    public init(session: UUID, kind: Kind, sender: String, recipient: String, createdAt: Date = Date(),
                ice: IceParameters? = nil, candidates: [IceCandidate] = [], reason: String? = nil) {
        self.session = session
        self.kind = kind
        self.sender = sender
        self.recipient = recipient
        self.createdAt = createdAt
        self.ice = ice
        self.candidates = candidates
        self.reason = reason
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SignalEnvelope {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(SignalEnvelope.self, from: data)
    }
}

/// Delivers signaling messages between the user's devices (CloudKit in the
/// apps, in-memory in tests). Handlers may be called on any queue.
public protocol SignalingTransport: AnyObject {
    func send(_ envelope: SignalEnvelope, completion: @escaping (Error?) -> Void)
    func addHandler(id: UUID, _ handler: @escaping (SignalEnvelope) -> Void)
    func removeHandler(id: UUID)
    /// Checks for new messages now instead of waiting for a push or the idle poll.
    func pollSoon()
}

/// Resolves a sender's device ID to its registry entry (and so its public key).
public protocol PeerDirectory: AnyObject {
    func peer(id: String, completion: @escaping (PeerDevice?) -> Void)
}

/// Supplies STUN/TURN servers, typically fresh TURN credentials from the Worker.
public protocol IceServerProvider: AnyObject {
    func iceServers(completion: @escaping (IceServers) -> Void)
}

public final class StaticIceServerProvider: IceServerProvider {
    private let servers: IceServers

    public init(_ servers: IceServers) {
        self.servers = servers
    }

    public func iceServers(completion: @escaping (IceServers) -> Void) {
        completion(servers)
    }
}

/// In-process signaling for tests and previews.
public final class InMemorySignalingHub {
    private let lock = NSLock()
    private var endpoints: [String: Endpoint] = [:]
    public var delay: TimeInterval = 0

    public init() {}

    public func endpoint(for deviceID: String) -> SignalingTransport {
        lock.lock()
        defer { lock.unlock() }
        if let existing = endpoints[deviceID] { return existing }
        let endpoint = Endpoint(hub: self)
        endpoints[deviceID] = endpoint
        return endpoint
    }

    fileprivate func deliver(_ envelope: SignalEnvelope) {
        lock.lock()
        let target = endpoints[envelope.recipient]
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            target?.receive(envelope)
        }
    }

    final class Endpoint: SignalingTransport {
        private weak var hub: InMemorySignalingHub?
        private let lock = NSLock()
        private var handlers: [UUID: (SignalEnvelope) -> Void] = [:]

        init(hub: InMemorySignalingHub) {
            self.hub = hub
        }

        func send(_ envelope: SignalEnvelope, completion: @escaping (Error?) -> Void) {
            hub?.deliver(envelope)
            completion(nil)
        }

        func addHandler(id: UUID, _ handler: @escaping (SignalEnvelope) -> Void) {
            lock.lock()
            handlers[id] = handler
            lock.unlock()
        }

        func removeHandler(id: UUID) {
            lock.lock()
            handlers[id] = nil
            lock.unlock()
        }

        func pollSoon() {}

        fileprivate func receive(_ envelope: SignalEnvelope) {
            lock.lock()
            let current = Array(handlers.values)
            lock.unlock()
            for handler in current { handler(envelope) }
        }
    }
}
