import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An IPv4 or IPv6 address plus UDP port, independent of `sockaddr` layout.
public struct SocketAddress: Hashable, Codable, CustomStringConvertible {
    public enum Family: String, Codable, CaseIterable {
        case ipv4
        case ipv6

        var posix: Int32 { self == .ipv4 ? AF_INET : AF_INET6 }
    }

    public let family: Family
    /// 4 or 16 bytes in network order.
    public let bytes: [UInt8]
    public let port: UInt16

    public init(family: Family, bytes: [UInt8], port: UInt16) {
        precondition(bytes.count == (family == .ipv4 ? 4 : 16))
        self.family = family
        self.bytes = bytes
        self.port = port
    }

    /// Parses a numeric IPv4 or IPv6 address (no brackets, no host names).
    public init?(ip: String, port: UInt16) {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            self.init(family: .ipv4, bytes: withUnsafeBytes(of: &v4) { Array($0) }, port: port)
            return
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, ip, &v6) == 1 {
            self.init(family: .ipv6, bytes: withUnsafeBytes(of: &v6) { Array($0) }, port: port)
            return
        }
        return nil
    }

    public var ip: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var raw = bytes
        _ = inet_ntop(family.posix, &raw, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }

    public var description: String {
        family == .ipv4 ? "\(ip):\(port)" : "[\(ip)]:\(port)"
    }

    public func with(port: UInt16) -> SocketAddress {
        SocketAddress(family: family, bytes: bytes, port: port)
    }

    public var isLoopback: Bool {
        family == .ipv4 ? bytes[0] == 127 : bytes == [UInt8](repeating: 0, count: 15) + [1]
    }

    public var isLinkLocal: Bool {
        family == .ipv4 ? (bytes[0] == 169 && bytes[1] == 254) : (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
    }

    // MARK: Codable as "ip" + "port" so signaling payloads stay readable.

    private enum CodingKeys: String, CodingKey {
        case ip
        case port
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ip = try container.decode(String.self, forKey: .ip)
        let port = try container.decode(UInt16.self, forKey: .port)
        guard let address = SocketAddress(ip: ip, port: port) else {
            throw DecodingError.dataCorruptedError(forKey: .ip, in: container, debugDescription: "not a numeric IP address")
        }
        self = address
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ip, forKey: .ip)
        try container.encode(port, forKey: .port)
    }

    // MARK: sockaddr bridging

    init?(storage: UnsafePointer<sockaddr>) {
        switch Int32(storage.pointee.sa_family) {
        case AF_INET:
            let sin = UnsafeRawPointer(storage).load(as: sockaddr_in.self)
            var addr = sin.sin_addr
            self.init(family: .ipv4, bytes: withUnsafeBytes(of: &addr) { Array($0) }, port: UInt16(bigEndian: sin.sin_port))
        case AF_INET6:
            let sin6 = UnsafeRawPointer(storage).load(as: sockaddr_in6.self)
            var addr = sin6.sin6_addr
            self.init(family: .ipv6, bytes: withUnsafeBytes(of: &addr) { Array($0) }, port: UInt16(bigEndian: sin6.sin6_port))
        default:
            return nil
        }
    }

    func withSockaddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        switch family {
        case .ipv4:
            var sin = sockaddr_in()
            #if canImport(Darwin)
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: bytes) }
            return withUnsafePointer(to: &sin) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        case .ipv6:
            var sin6 = sockaddr_in6()
            #if canImport(Darwin)
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: bytes) }
            return withUnsafePointer(to: &sin6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
    }

    /// Blocking DNS lookup (`getaddrinfo`). On NAT64 networks this returns
    /// synthesized IPv6 addresses for IPv4-only hosts. Call off the main thread.
    public static func resolve(host: String, port: UInt16) -> [SocketAddress] {
        if let literal = SocketAddress(ip: host, port: port) { return [literal] }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = udpSocketType
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [SocketAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if let sa = entry.pointee.ai_addr, let address = SocketAddress(storage: sa), !addresses.contains(address) {
                addresses.append(address)
            }
            cursor = entry.pointee.ai_next
        }
        return addresses
    }
}

#if canImport(Glibc)
let udpSocketType = Int32(SOCK_DGRAM.rawValue)
#else
let udpSocketType = SOCK_DGRAM
#endif

/// Addresses of active, non-loopback interfaces (link-local IPv6 excluded).
public enum LocalInterfaces {
    public static func addresses(includeLoopback: Bool = false) -> [SocketAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var results: [SocketAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(truncatingIfNeeded: entry.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, let sa = entry.pointee.ifa_addr,
                  let address = SocketAddress(storage: sa) else { continue }
            if address.isLinkLocal { continue }
            let isLoopback = address.isLoopback || flags & Int32(IFF_LOOPBACK) != 0
            if isLoopback && !includeLoopback { continue }
            if !results.contains(address) { results.append(address) }
        }
        return results
    }
}
