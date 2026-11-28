#if canImport(CloudKit)
import CloudKit
import Foundation
import PocketMacConnectivity
import PocketMacCrypto
#if os(macOS)
import Security
#endif

/// Build-time settings injected into Info.plist. The CloudKit container comes
/// from `Config/PocketMac.xcconfig`. The TURN host and app token come from
/// git-ignored `Config/Local.xcconfig`, which that file includes last.
public struct CloudConfiguration {
    public var containerIdentifier: String?
    public var turnWorkerHost: String?
    public var turnAppToken: String?

    public static func fromMainBundle() -> CloudConfiguration {
        func value(_ key: String) -> String? {
            guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.hasPrefix("$(") ? nil : trimmed
        }
        return CloudConfiguration(
            containerIdentifier: value("PocketMacCloudKitContainer"),
            turnWorkerHost: value("PocketMacTurnWorkerHost"),
            turnAppToken: value("PocketMacTurnAppToken")
        )
    }
}

/// Everything a device needs for remote connections: its identity, the
/// CloudKit registry/signaling, and TURN credentials.
public final class CloudServices {
    public enum SetupError: Error, CustomStringConvertible {
        case identity(Error)
        case notConfigured(String)

        public var description: String {
            switch self {
            case let .identity(error): return "Could not load this device's key: \(error)"
            case let .notConfigured(reason): return reason
            }
        }
    }

    public let identity: LocalIdentity
    public let directory: CloudDirectory
    public let iceServers: TurnCredentialProvider
    public let configuration: CloudConfiguration

    public init(identity: LocalIdentity, directory: CloudDirectory, iceServers: TurnCredentialProvider, configuration: CloudConfiguration) {
        self.identity = identity
        self.directory = directory
        self.iceServers = iceServers
        self.configuration = configuration
    }

    public static func make(name: String, platform: PeerDevice.Platform, idlePollInterval: TimeInterval,
                            configuration: CloudConfiguration = .fromMainBundle()) -> Result<CloudServices, SetupError> {
        guard let container = configuration.containerIdentifier else {
            return .failure(.notConfigured("No CloudKit container is configured (POCKETMAC_CLOUDKIT_CONTAINER)."))
        }
        // CKContainer raises an Objective-C exception for containers missing
        // from the entitlements; detect that up front where the OS lets us.
        #if os(macOS)
        guard hasContainerEntitlement(container) else {
            return .failure(.notConfigured("This build is not signed with the iCloud entitlement for \(container). See README: CloudKit setup."))
        }
        #endif
        let stored: (deviceID: String, keyPair: DeviceKeyPair)
        do {
            stored = try DeviceIdentityStore.loadOrCreate()
        } catch {
            return .failure(.identity(error))
        }
        let identity = LocalIdentity(deviceID: stored.deviceID, keyPair: stored.keyPair, name: name, platform: platform)
        let directory = CloudDirectory(containerIdentifier: container, identity: identity, idlePollInterval: idlePollInterval)
        let turn = TurnCredentialProvider(workerHost: configuration.turnWorkerHost, appToken: configuration.turnAppToken, deviceID: identity.deviceID)
        return .success(CloudServices(identity: identity, directory: directory, iceServers: turn, configuration: configuration))
    }

    #if os(macOS)
    private static func hasContainerEntitlement(_ container: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let containers = value as? [String] else { return false }
        return containers.contains(container)
    }
    #endif
}
#endif
