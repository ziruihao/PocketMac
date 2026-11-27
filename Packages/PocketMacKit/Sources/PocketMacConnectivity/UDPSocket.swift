import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum SocketError: Error, CustomStringConvertible {
    case posix(String, Int32)

    public var description: String {
        switch self {
        case let .posix(call, code): return "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// A non-blocking UDP socket bound to the wildcard address. One socket can
/// talk to STUN/TURN servers and to any number of peers, which ICE needs:
/// the NAT mapping a STUN server observes must be the one peers punch through.
/// Callbacks run on `queue`.
public final class UDPSocket {
    public let family: SocketAddress.Family
    public private(set) var localPort: UInt16 = 0
    public var onPacket: ((Data, SocketAddress) -> Void)?

    private let fd: Int32
    private let source: DispatchSourceRead
    private var buffer = [UInt8](repeating: 0, count: 4096)
    private var closed = false

    public init(family: SocketAddress.Family, port: UInt16 = 0, queue: DispatchQueue) throws {
        self.family = family
        let fd = socket(family.posix, udpSocketType, 0)
        guard fd >= 0 else { throw SocketError.posix("socket", errno) }

        var one: Int32 = 1
        if family == .ipv6 {
            setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        // Keyframes leave as bursts of ~100 datagrams; give the kernel room.
        var bufferSize: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

        let wildcard = SocketAddress(family: family, bytes: [UInt8](repeating: 0, count: family == .ipv4 ? 4 : 16), port: port)
        guard wildcard.withSockaddr({ bind(fd, $0, $1) }) == 0 else {
            let code = errno
            closeDescriptor(fd)
            throw SocketError.posix("bind", code)
        }

        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let boundPort = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> UInt16 in
                guard getsockname(fd, pointer, &length) == 0 else { return 0 }
                return SocketAddress(storage: pointer)?.port ?? 0
            }
        }

        self.fd = fd
        localPort = boundPort
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { closeDescriptor(fd) }
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
    }

    deinit {
        close()
    }

    @discardableResult
    public func send(_ data: Data, to address: SocketAddress) -> Bool {
        guard !closed, address.family == family else { return false }
        let sent = data.withUnsafeBytes { raw in
            address.withSockaddr { sendto(fd, raw.baseAddress, raw.count, 0, $0, $1) }
        }
        return sent == data.count
    }

    public func close() {
        guard !closed else { return }
        closed = true
        onPacket = nil
        source.cancel()
    }

    private func drain() {
        var storage = sockaddr_storage()
        while !closed {
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, raw.baseAddress, raw.count, 0, $0, &length)
                    }
                }
            }
            guard count > 0 else { return }
            let from = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { SocketAddress(storage: $0) }
            }
            if let from {
                onPacket?(Data(buffer[0..<count]), from)
            }
        }
    }
}

private func closeDescriptor(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}
