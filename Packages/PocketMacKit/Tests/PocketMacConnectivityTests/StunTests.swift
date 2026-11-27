import Foundation
import XCTest
@testable import PocketMacConnectivity

extension Data {
    init(hex: String) {
        let chars = Array(hex.filter { !$0.isWhitespace })
        self.init(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }
}

/// RFC 5769 test vectors.
final class StunTests: XCTestCase {
    private let password = Data("VOkJxbRl1RmTxUk/WvJxBt".utf8)

    private let request = Data(hex: """
        00010058 2112a442 b7e7a701 bc34d686 fa87dfae 80220010 5354554e 20746573
        7420636c 69656e74 00240004 6e0001ff 80290008 932ff9b1 51263b36 00060009
        6576746a 3a683676 59202020 00080014 9aeaa70c bfd8cb56 781ef2b5 b2d3f249
        c1b571a2 80280004 e57a3bcf
        """)

    private let ipv4Response = Data(hex: """
        0101003c2112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f72
        20002000080001a147e112a643000800142b91f599fd9e90c38c7489f92af9ba53f06b
        e7d780280004c07d4c96
        """)

    private let ipv6Response = Data(hex: """
        010100482112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f72
        20002000140002a1470113a9faa5d3f179bc25f4b5bed2b9d900080014a382954e4be6
        7bf11784c97c8292c275bfe3ed4180280004c8fb0b4c
        """)

    func testSampleRequest() throws {
        XCTAssertTrue(StunMessage.looksLikeStun(request))
        let message = try StunMessage.decode(request)
        XCTAssertEqual(message.type, StunMessage.MessageType.bindingRequest)
        XCTAssertEqual(message.string(StunMessage.Attribute.username), "evtj:h6vY")
        XCTAssertEqual(message.string(StunMessage.Attribute.software), "STUN test client")
        XCTAssertEqual(message.uint32(StunMessage.Attribute.priority), 0x6E00_01FF)
        XCTAssertTrue(StunMessage.verifyIntegrity(request, key: password))
        XCTAssertFalse(StunMessage.verifyIntegrity(request, key: Data("wrong".utf8)))
        XCTAssertTrue(StunMessage.verifyFingerprint(request))
    }

    func testSampleResponses() throws {
        let v4 = try StunMessage.decode(ipv4Response)
        XCTAssertEqual(v4.xorAddress(StunMessage.Attribute.xorMappedAddress), SocketAddress(ip: "192.0.2.1", port: 32853))
        XCTAssertTrue(StunMessage.verifyIntegrity(ipv4Response, key: password))
        XCTAssertTrue(StunMessage.verifyFingerprint(ipv4Response))

        let v6 = try StunMessage.decode(ipv6Response)
        XCTAssertEqual(v6.xorAddress(StunMessage.Attribute.xorMappedAddress), SocketAddress(ip: "2001:db8:1234:5678:11:2233:4455:6677", port: 32853))
        XCTAssertTrue(StunMessage.verifyIntegrity(ipv6Response, key: password))
        XCTAssertTrue(StunMessage.verifyFingerprint(ipv6Response))
    }

    func testEncodeRoundTripWithIntegrityAndFingerprint() throws {
        var message = StunMessage(type: StunMessage.MessageType.bindingSuccess)
        message.addXorAddress(StunMessage.Attribute.xorMappedAddress, SocketAddress(ip: "2001:db8::1", port: 5000)!)
        message.add(StunMessage.Attribute.username, string: "abc")
        let raw = message.encode(integrityKey: password, fingerprint: true)
        let decoded = try StunMessage.decode(raw)
        XCTAssertEqual(decoded.xorAddress(StunMessage.Attribute.xorMappedAddress), SocketAddress(ip: "2001:db8::1", port: 5000))
        XCTAssertEqual(decoded.string(StunMessage.Attribute.username), "abc")
        XCTAssertTrue(StunMessage.verifyIntegrity(raw, key: password))
        XCTAssertTrue(StunMessage.verifyFingerprint(raw))

        var tampered = raw
        tampered[25] ^= 1
        XCTAssertFalse(StunMessage.verifyIntegrity(tampered, key: password))
    }

    func testErrorCodeAndTypes() throws {
        var message = StunMessage(type: StunMessage.MessageType.error(StunMessage.MessageType.allocateRequest))
        message.addErrorCode(438, reason: "Stale Nonce")
        let decoded = try StunMessage.decode(message.encode())
        XCTAssertEqual(decoded.errorCode, 438)
        XCTAssertTrue(StunMessage.MessageType.isError(decoded.type))
        XCTAssertEqual(StunMessage.MessageType.requestMethod(of: decoded.type), StunMessage.MessageType.allocateRequest)
        XCTAssertFalse(StunMessage.looksLikeStun(Data([0xF2] + [UInt8](repeating: 0, count: 40))))
        XCTAssertFalse(StunMessage.looksLikeStun(Data("PM".utf8) + Data(count: 30)))
    }

    func testLongTermKey() {
        // MD5("user:realm:pass")
        XCTAssertEqual(
            StunMessage.longTermKey(username: "user", realm: "realm", password: "pass").map { String(format: "%02x", $0) }.joined(),
            "8493fbc53ba582fb4c044c456bdc40eb"
        )
    }
}

final class IceConfigurationTests: XCTestCase {
    func testParsesCloudflareResponse() throws {
        let json = Data("""
        {"iceServers":[{"urls":["stun:stun.cloudflare.com:3478","stun:stun.cloudflare.com:53"]},
         {"urls":["turn:turn.cloudflare.com:53?transport=udp","turn:turn.cloudflare.com:3478?transport=udp",
                  "turn:turn.cloudflare.com:3478?transport=tcp","turns:turn.cloudflare.com:5349?transport=tcp"],
          "username":"u","credential":"c"}],"ttl":86400}
        """.utf8)
        let (servers, ttl) = try IceServers.parse(json: json)
        XCTAssertEqual(ttl, 86400)
        XCTAssertEqual(servers.stun, [HostPort(host: "stun.cloudflare.com", port: 3478), HostPort(host: "stun.cloudflare.com", port: 53)])
        XCTAssertEqual(servers.turn.map(\.endpoint), [HostPort(host: "turn.cloudflare.com", port: 3478), HostPort(host: "turn.cloudflare.com", port: 53)])
        XCTAssertEqual(servers.turn.first?.username, "u")
    }

    func testURLParsing() {
        XCTAssertEqual(IceServers.parseURL("stun:[2001:db8::1]:3479")?.endpoint, HostPort(host: "2001:db8::1", port: 3479))
        XCTAssertEqual(IceServers.parseURL("turn:example.com")?.endpoint, HostPort(host: "example.com", port: 3478))
        XCTAssertEqual(IceServers.parseURL("turns:example.com:443?transport=tcp")?.transport, "tcp")
        XCTAssertNil(IceServers.parseURL("nonsense"))
    }

    func testSocketAddress() throws {
        let v4 = try XCTUnwrap(SocketAddress(ip: "10.0.0.7", port: 9))
        XCTAssertEqual(v4.description, "10.0.0.7:9")
        let v6 = try XCTUnwrap(SocketAddress(ip: "::1", port: 9))
        XCTAssertTrue(v6.isLoopback)
        XCTAssertEqual(v6.description, "[::1]:9")
        XCTAssertTrue(SocketAddress(ip: "fe80::1", port: 1)!.isLinkLocal)
        let decoded = try JSONDecoder().decode(SocketAddress.self, from: JSONEncoder().encode(v4))
        XCTAssertEqual(decoded, v4)
        XCTAssertNil(SocketAddress(ip: "example.com", port: 1))
    }
}
