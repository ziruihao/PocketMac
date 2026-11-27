import Dispatch
import Foundation
import XCTest
import PocketMacCrypto
import PocketMacProtocol
@testable import PocketMacConnectivity

/// End-to-end ICE + Noise over real UDP sockets on loopback.
final class IceAgentTests: XCTestCase {
    private let queue = DispatchQueue(label: "ice-tests")

    private func loopbackOptions(_ kinds: Set<IceCandidate.Kind>) -> IceAgent.Options {
        var options = IceAgent.Options()
        options.candidateKinds = kinds
        options.includeLoopback = true
        options.families = [.ipv4]
        options.gatherTimeout = 3
        options.connectTimeout = 8
        return options
    }

    private func gather(_ agent: IceAgent) -> [IceCandidate] {
        let done = expectation(description: "gathered")
        var result: [IceCandidate] = []
        queue.async {
            agent.gather { candidates in
                result = candidates
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 10)
        return result
    }

    /// Exchanges candidates, waits for ICE on both sides, then runs the Noise
    /// handshake and swaps one message each way.
    private func connectAndExchange(client: IceAgent, host: IceAgent, file: StaticString = #filePath, line: UInt = #line) throws {
        let clientCandidates = gather(client)
        let hostCandidates = gather(host)
        XCTAssertFalse(clientCandidates.isEmpty, "client gathered nothing", file: file, line: line)
        XCTAssertFalse(hostCandidates.isEmpty, "host gathered nothing", file: file, line: line)

        let phoneKey = DeviceKeyPair(), macKey = DeviceKeyPair()
        let prologue = Data("PocketMac test".utf8)
        let clientChannel = try SecureChannel(agent: client, role: .initiator, localKey: phoneKey, remoteKey: macKey.publicKey, prologue: prologue, queue: queue)
        let hostChannel = try SecureChannel(agent: host, role: .responder, localKey: macKey, remoteKey: phoneKey.publicKey, prologue: prologue, queue: queue)

        let clientReady = expectation(description: "client connected")
        let hostReady = expectation(description: "host handshake")
        let gotHello = expectation(description: "host got hello")
        let gotAck = expectation(description: "client got ack")
        let hello = Hello(
            maxStreamWidth: 2000, maxStreamHeight: 1000, deviceName: "Phone",
            viewport: Viewport(revision: 0, widthPoints: 400, heightPoints: 300, scale: 2)
        )
        let ack = HelloAck(sessionID: 7, streamWidth: 1920, streamHeight: 1080, viewportRevision: 0, hostName: "Mac")

        queue.async {
            hostChannel.onMessage = { message in
                if case .hello(hello) = message {
                    gotHello.fulfill()
                    hostChannel.send(.helloAck(ack))
                }
            }
            clientChannel.onMessage = { message in
                if case .helloAck(ack) = message { gotAck.fulfill() }
            }
            hostChannel.handshake { error in
                XCTAssertNil(error, file: file, line: line)
                hostReady.fulfill()
            }
            client.onStateChange = { state in
                switch state {
                case .connected:
                    clientChannel.handshake { error in
                        XCTAssertNil(error, file: file, line: line)
                        clientReady.fulfill()
                        clientChannel.send(.hello(hello))
                    }
                case let .failed(reason):
                    XCTFail("client ICE failed: \(reason)", file: file, line: line)
                default:
                    break
                }
            }
            host.setRemote(parameters: client.localParameters, candidates: clientCandidates)
            client.setRemote(parameters: host.localParameters, candidates: hostCandidates)
        }
        wait(for: [clientReady, hostReady, gotHello, gotAck], timeout: 15)
        queue.sync {
            XCTAssertNotNil(client.selectedPath, file: file, line: line)
            XCTAssertNotNil(host.selectedPath, file: file, line: line)
            clientChannel.cancel()
            hostChannel.cancel()
        }
    }

    func testHostCandidatesOnLoopback() throws {
        let client = try IceAgent(role: .controlling, servers: IceServers(), options: loopbackOptions([.host]), queue: queue)
        let host = try IceAgent(role: .controlled, servers: IceServers(), options: loopbackOptions([.host]), queue: queue)
        try connectAndExchange(client: client, host: host)
        queue.sync { XCTAssertEqual(client.selectedPath?.isRelayed, false) }
    }

    func testServerReflexiveViaStun() throws {
        let server = try FakeStunServer(queue: queue)
        let stun = IceServers(stun: [HostPort(host: "127.0.0.1", port: server.port)])
        let client = try IceAgent(role: .controlling, servers: stun, options: loopbackOptions([.serverReflexive]), queue: queue)
        let host = try IceAgent(role: .controlled, servers: stun, options: loopbackOptions([.serverReflexive]), queue: queue)
        let candidates = gather(client)
        XCTAssertEqual(candidates.map(\.kind), [.serverReflexive])
        XCTAssertEqual(candidates.first?.address.ip, "127.0.0.1")
        XCTAssertGreaterThan(server.requests, 0)

        // A second, fresh pair connects using only reflexive candidates.
        let client2 = try IceAgent(role: .controlling, servers: stun, options: loopbackOptions([.serverReflexive]), queue: queue)
        try connectAndExchange(client: client2, host: host)
        queue.sync { client.close() }
    }

    func testFailsWhenNothingAnswers() throws {
        var options = loopbackOptions([.host])
        options.connectTimeout = 0.5
        let agent = try IceAgent(role: .controlling, servers: IceServers(), options: options, queue: queue)
        _ = gather(agent)
        let failed = expectation(description: "failed")
        queue.async {
            agent.onStateChange = { state in
                if case .failed = state { failed.fulfill() }
            }
            agent.setRemote(
                parameters: IceParameters.random(),
                candidates: [IceCandidate(kind: .host, address: SocketAddress(ip: "127.0.0.1", port: 9)!)]
            )
        }
        wait(for: [failed], timeout: 5)
        queue.sync { agent.close() }
    }

    func testIgnoresChecksWithWrongPassword() throws {
        let agent = try IceAgent(role: .controlled, servers: IceServers(), options: loopbackOptions([.host]), queue: queue)
        let candidates = gather(agent)
        let target = try XCTUnwrap(candidates.first { $0.address.isLoopback }?.address)
        let probe = try UDPSocket(family: .ipv4, queue: queue)
        let answered = expectation(description: "no answer")
        answered.isInverted = true
        queue.sync {
            probe.onPacket = { _, _ in answered.fulfill() }
            var request = StunMessage(type: StunMessage.MessageType.bindingRequest)
            request.add(StunMessage.Attribute.username, string: "\(agent.localParameters.ufrag):x")
            probe.send(request.encode(integrityKey: Data("not the password".utf8), fingerprint: true), to: target)
        }
        wait(for: [answered], timeout: 0.5)
        queue.sync {
            probe.close()
            agent.close()
        }
    }

    /// Runs against a real TURN server when POCKETMAC_TEST_TURN is
    /// `host:port:username:password` (CI starts coturn on loopback).
    func testRelayThroughTurnServer() throws {
        guard let spec = ProcessInfo.processInfo.environment["POCKETMAC_TEST_TURN"] else {
            throw XCTSkip("Set POCKETMAC_TEST_TURN=host:port:user:pass to run against a TURN server")
        }
        let parts = spec.split(separator: ":").map(String.init)
        guard parts.count == 4, let port = UInt16(parts[1]) else {
            XCTFail("POCKETMAC_TEST_TURN must be host:port:user:pass")
            return
        }
        let turn = IceServers(turn: [TurnServer(endpoint: HostPort(host: parts[0], port: port), username: parts[2], credential: parts[3])])

        // Relay on one side only.
        do {
            let client = try IceAgent(role: .controlling, servers: turn, options: loopbackOptions([.relay]), queue: queue)
            let host = try IceAgent(role: .controlled, servers: IceServers(), options: loopbackOptions([.host]), queue: queue)
            try connectAndExchange(client: client, host: host)
            queue.sync {
                XCTAssertEqual(client.selectedPath?.viaLocalRelay, true)
                XCTAssertEqual(host.selectedPath?.remoteKind, .relay)
            }
        }
        // Relay on both sides.
        do {
            let client = try IceAgent(role: .controlling, servers: turn, options: loopbackOptions([.relay]), queue: queue)
            let host = try IceAgent(role: .controlled, servers: turn, options: loopbackOptions([.relay]), queue: queue)
            let candidates = gather(client)
            XCTAssertEqual(candidates.map(\.kind), [.relay])
            let fresh = try IceAgent(role: .controlling, servers: turn, options: loopbackOptions([.relay]), queue: queue)
            try connectAndExchange(client: fresh, host: host)
            queue.sync { client.close() }
        }
    }

    func testWrongTurnCredentialsDoNotHangGathering() throws {
        guard let spec = ProcessInfo.processInfo.environment["POCKETMAC_TEST_TURN"] else {
            throw XCTSkip("Set POCKETMAC_TEST_TURN=host:port:user:pass to run against a TURN server")
        }
        let parts = spec.split(separator: ":").map(String.init)
        let turn = IceServers(turn: [TurnServer(endpoint: HostPort(host: parts[0], port: UInt16(parts[1])!), username: parts[2], credential: "wrong")])
        var options = loopbackOptions([.relay])
        options.gatherTimeout = 5
        let agent = try IceAgent(role: .controlling, servers: turn, options: options, queue: queue)
        let start = Date()
        XCTAssertEqual(gather(agent), [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.5, "a 401 should end gathering early")
        queue.sync { agent.close() }
    }
}

/// Answers STUN Binding requests with the observed source address.
final class FakeStunServer {
    let socket: UDPSocket
    private(set) var requests = 0

    var port: UInt16 { socket.localPort }

    init(queue: DispatchQueue) throws {
        socket = try UDPSocket(family: .ipv4, queue: queue)
        socket.onPacket = { [weak self] data, from in
            guard let self, let request = try? StunMessage.decode(data),
                  request.type == StunMessage.MessageType.bindingRequest else { return }
            self.requests += 1
            var response = StunMessage(type: StunMessage.MessageType.bindingSuccess, transactionID: request.transactionID)
            response.addXorAddress(StunMessage.Attribute.xorMappedAddress, from)
            self.socket.send(response.encode(fingerprint: true), to: from)
        }
    }
}
