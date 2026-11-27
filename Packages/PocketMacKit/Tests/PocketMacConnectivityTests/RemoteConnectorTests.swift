import Dispatch
import Foundation
import XCTest
import PocketMacCrypto
import PocketMacProtocol
@testable import PocketMacConnectivity

final class StaticDirectory: PeerDirectory {
    var peers: [String: PeerDevice] = [:]

    func peer(id: String, completion: @escaping (PeerDevice?) -> Void) {
        completion(peers[id])
    }
}

final class RemoteConnectorTests: XCTestCase {
    private let clientQueue = DispatchQueue(label: "client")
    private let hostQueue = DispatchQueue(label: "host")

    private var options: IceAgent.Options {
        var options = IceAgent.Options()
        options.candidateKinds = [.host]
        options.includeLoopback = true
        options.families = [.ipv4]
        options.gatherTimeout = 1
        return options
    }

    private func identities() -> (phone: LocalIdentity, mac: LocalIdentity) {
        (LocalIdentity(deviceID: "phone-1", keyPair: DeviceKeyPair(), name: "iPhone Duo", platform: .phone),
         LocalIdentity(deviceID: "mac-1", keyPair: DeviceKeyPair(), name: "zBlade", platform: .mac))
    }

    func testOfferAnswerConnectAndExchange() throws {
        let (phone, mac) = identities()
        let hub = InMemorySignalingHub()
        hub.delay = 0.05
        let directory = StaticDirectory()
        directory.peers[phone.deviceID] = phone.asPeer
        let noServers = StaticIceServerProvider(IceServers())

        let responder = RemoteSessionResponder(identity: mac, signaling: hub.endpoint(for: mac.deviceID), directory: directory,
                                               servers: noServers, options: options, queue: hostQueue)
        let hostGotChannel = expectation(description: "host channel")
        let hostGotHello = expectation(description: "hello over the encrypted channel")
        var hostChannel: SecureChannel?
        responder.onChannel = { channel, peer in
            XCTAssertEqual(peer.id, phone.deviceID)
            hostChannel = channel
            channel.onMessage = { message in
                if case .hello = message { hostGotHello.fulfill() }
            }
            hostGotChannel.fulfill()
        }
        responder.start()

        let initiator = RemoteSessionInitiator(identity: phone, host: mac.asPeer, signaling: hub.endpoint(for: phone.deviceID),
                                               servers: noServers, options: options, queue: clientQueue)
        var progress: [RemoteSessionInitiator.Progress] = []
        initiator.onProgress = { progress.append($0) }
        let clientConnected = expectation(description: "client connected")
        var clientChannel: SecureChannel?
        initiator.start { result in
            switch result {
            case let .success(channel):
                clientChannel = channel
                XCTAssertTrue(channel.isEncrypted)
                XCTAssertEqual(channel.path?.isRelayed, false)
                channel.send(.hello(Hello(
                    maxStreamWidth: 100, maxStreamHeight: 50, deviceName: "iPhone Duo",
                    viewport: Viewport(revision: 0, widthPoints: 100, heightPoints: 50, scale: 2)
                )))
                clientConnected.fulfill()
            case let .failure(error):
                XCTFail("connect failed: \(error)")
            }
        }
        wait(for: [clientConnected, hostGotChannel, hostGotHello], timeout: 15)
        clientQueue.sync {
            XCTAssertEqual(progress, [.gathering, .waitingForAnswer, .connecting])
            clientChannel?.cancel()
        }
        hostQueue.sync { hostChannel?.cancel() }
        responder.stop()
    }

    func testUnknownDeviceIsRejected() throws {
        let (phone, mac) = identities()
        let hub = InMemorySignalingHub()
        let responder = RemoteSessionResponder(identity: mac, signaling: hub.endpoint(for: mac.deviceID), directory: StaticDirectory(),
                                               servers: StaticIceServerProvider(IceServers()), options: options, queue: hostQueue)
        responder.onChannel = { _, _ in XCTFail("must not connect") }
        responder.start()

        let initiator = RemoteSessionInitiator(identity: phone, host: mac.asPeer, signaling: hub.endpoint(for: phone.deviceID),
                                               servers: StaticIceServerProvider(IceServers()), options: options, queue: clientQueue)
        let rejected = expectation(description: "rejected")
        initiator.start { result in
            if case .failure(.rejected) = result { rejected.fulfill() } else { XCTFail("expected rejection, got \(result)") }
        }
        wait(for: [rejected], timeout: 10)
        responder.stop()
    }

    func testNoAnswerTimesOut() throws {
        let (phone, mac) = identities()
        var timeouts = RemoteConnectTimeouts()
        timeouts.answer = 0.5
        timeouts.answerPollInterval = 0.1
        let initiator = RemoteSessionInitiator(identity: phone, host: mac.asPeer, signaling: InMemorySignalingHub().endpoint(for: phone.deviceID),
                                               servers: StaticIceServerProvider(IceServers()), options: options, timeouts: timeouts, queue: clientQueue)
        let failed = expectation(description: "no answer")
        initiator.start { result in
            XCTAssertEqual(result.error, .noAnswer)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 10)
    }

    func testEnvelopeRoundTrip() throws {
        let envelope = SignalEnvelope(session: UUID(), kind: .offer, sender: "a", recipient: "b",
                                      createdAt: Date(timeIntervalSince1970: 1_800_000_000.123),
                                      ice: IceParameters(ufrag: "u", password: "p"),
                                      candidates: [IceCandidate(kind: .relay, address: SocketAddress(ip: "203.0.113.9", port: 4000)!)])
        XCTAssertEqual(try SignalEnvelope.decode(envelope.encoded()), envelope)
    }
}

private extension Result {
    var error: Failure? {
        if case let .failure(error) = self { return error }
        return nil
    }
}
