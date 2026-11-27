import Foundation

public struct IceParameters: Codable, Equatable {
    public var ufrag: String
    public var password: String

    public init(ufrag: String, password: String) {
        self.ufrag = ufrag
        self.password = password
    }

    public static func random() -> IceParameters {
        IceParameters(ufrag: randomToken(8), password: randomToken(24))
    }

    private static func randomToken(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        return String((0..<length).map { _ in alphabet.randomElement()! })
    }
}

public struct IceCandidate: Codable, Hashable, CustomStringConvertible {
    public enum Kind: String, Codable, CaseIterable {
        case host
        case serverReflexive = "srflx"
        case peerReflexive = "prflx"
        case relay

        var typePreference: UInt32 {
            switch self {
            case .host: return 126
            case .peerReflexive: return 110
            case .serverReflexive: return 100
            case .relay: return 0
            }
        }
    }

    public var kind: Kind
    public var address: SocketAddress
    public var priority: UInt32

    public init(kind: Kind, address: SocketAddress, priority: UInt32? = nil) {
        self.kind = kind
        self.address = address
        self.priority = priority ?? Self.priority(kind: kind, family: address.family)
    }

    /// RFC 8445 §5.1.2.1 with a single component.
    public static func priority(kind: Kind, family: SocketAddress.Family) -> UInt32 {
        let localPreference: UInt32 = family == .ipv4 ? 65535 : 65534
        return kind.typePreference << 24 | localPreference << 8 | 255
    }

    public var description: String { "\(kind.rawValue) \(address)" }
}

public struct HostPort: Equatable, CustomStringConvertible {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String { "\(host):\(port)" }
}

public struct TurnServer: Equatable {
    public var endpoint: HostPort
    public var username: String
    public var credential: String

    public init(endpoint: HostPort, username: String, credential: String) {
        self.endpoint = endpoint
        self.username = username
        self.credential = credential
    }
}

public struct IceServers: Equatable {
    public var stun: [HostPort]
    public var turn: [TurnServer]

    public init(stun: [HostPort] = [], turn: [TurnServer] = []) {
        self.stun = stun
        self.turn = turn
    }

    /// Cloudflare's free anycast STUN service; used when no credentials are available.
    public static let defaultStun = IceServers(stun: [HostPort(host: "stun.cloudflare.com", port: 3478)])

    /// Parses the `iceServers` JSON returned by the TURN credential Worker
    /// (the shape Cloudflare's `generate-ice-servers` API and WebRTC use).
    /// Only UDP transports are kept; TURN over TCP/TLS is not implemented.
    public static func parse(json: Data) throws -> (servers: IceServers, ttl: TimeInterval?) {
        struct Entry: Decodable {
            var urls: [String]
            var username: String?
            var credential: String?

            enum CodingKeys: String, CodingKey { case urls, username, credential }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let single = try? container.decode(String.self, forKey: .urls) {
                    urls = [single]
                } else {
                    urls = try container.decode([String].self, forKey: .urls)
                }
                username = try container.decodeIfPresent(String.self, forKey: .username)
                credential = try container.decodeIfPresent(String.self, forKey: .credential)
            }
        }
        struct Response: Decodable {
            var iceServers: [Entry]
            var ttl: Double?
        }

        let response = try JSONDecoder().decode(Response.self, from: json)
        var servers = IceServers()
        for entry in response.iceServers {
            for url in entry.urls {
                guard let parsed = parseURL(url) else { continue }
                switch parsed.scheme {
                case "stun":
                    if !servers.stun.contains(parsed.endpoint) { servers.stun.append(parsed.endpoint) }
                case "turn":
                    guard parsed.transport == "udp", let username = entry.username, let credential = entry.credential else { continue }
                    let server = TurnServer(endpoint: parsed.endpoint, username: username, credential: credential)
                    if !servers.turn.contains(server) { servers.turn.append(server) }
                default:
                    continue
                }
            }
        }
        // Port 53 is often filtered; prefer the standard port.
        servers.turn.sort { ($0.endpoint.port == 53 ? 1 : 0) < ($1.endpoint.port == 53 ? 1 : 0) }
        return (servers, response.ttl)
    }

    /// `stun:host:port`, `turn:host:port?transport=udp`, `turns:[v6]:port`.
    static func parseURL(_ url: String) -> (scheme: String, endpoint: HostPort, transport: String)? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let scheme = String(url[..<colon]).lowercased()
        var rest = String(url[url.index(after: colon)...])
        var transport = scheme == "turns" ? "tcp" : "udp"
        if let query = rest.firstIndex(of: "?") {
            let params = rest[rest.index(after: query)...]
            for pair in params.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0] == "transport" { transport = kv[1].lowercased() }
            }
            rest = String(rest[..<query])
        }
        let defaultPort: UInt16 = scheme == "turns" ? 5349 : 3478
        var host = rest
        var port = defaultPort
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":"), let p = UInt16(after.dropFirst()) { port = p }
        } else if let portColon = rest.lastIndex(of: ":") {
            host = String(rest[..<portColon])
            guard let p = UInt16(rest[rest.index(after: portColon)...]) else { return nil }
            port = p
        }
        guard !host.isEmpty else { return nil }
        return (scheme, HostPort(host: host, port: port), transport)
    }
}
