import Combine
import Foundation
import PocketMacCloud
import PocketMacConnectivity
import UIKit

/// The iPhone's view of the iCloud device registry: which Macs it can reach.
final class PairingModel: ObservableObject {
    @Published private(set) var cloudStatus = "Connecting to iCloud…"
    @Published private(set) var cloudReady = false
    @Published private(set) var macs: [PeerDevice] = []
    @Published private(set) var keyFingerprint: String?
    @Published private(set) var relayConfigured = false

    private(set) var cloud: CloudServices?

    init() {
        switch CloudServices.make(name: UIDevice.current.name, platform: .phone, idlePollInterval: 30) {
        case let .failure(error):
            cloudStatus = error.description
        case let .success(cloud):
            self.cloud = cloud
            keyFingerprint = cloud.identity.keyPair.publicKey.fingerprint
            relayConfigured = cloud.iceServers.isConfigured
            cloud.directory.onStatusChange = { [weak self] status in
                DispatchQueue.main.async {
                    self?.cloudReady = status == .ready
                    self?.cloudStatus = status.description
                }
            }
            cloud.directory.onDevicesChange = { [weak self] devices in
                DispatchQueue.main.async { self?.macs = devices.filter { $0.platform == .mac } }
            }
            cloud.directory.start()
        }
    }

    func refresh() {
        cloud?.directory.fetchChanges()
    }

    func forget(_ device: PeerDevice) {
        cloud?.directory.forget(device)
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        cloud?.directory.handleRemoteNotification(userInfo) ?? false
    }
}
