#if canImport(Security)
import Foundation
import PocketMacCrypto
import Security

/// Keeps this device's ID and X25519 private key in the Keychain. The item
/// is device-only (never synced through iCloud Keychain), so every device
/// has its own key and a stolen iCloud backup does not contain it.
public enum DeviceIdentityStore {
    public enum StoreError: Error, CustomStringConvertible {
        case keychain(OSStatus)
        case corrupt

        public var description: String {
            switch self {
            case let .keychain(status): return "Keychain error \(status)"
            case .corrupt: return "The stored device identity is unreadable"
            }
        }
    }

    private struct Stored: Codable {
        var deviceID: String
        var privateKey: Data
    }

    public static let defaultService = "com.ziruihao.PocketMac.device-identity"

    public static func loadOrCreate(service: String = defaultService) throws -> (deviceID: String, keyPair: DeviceKeyPair) {
        if let stored = try load(service: service) {
            return (stored.deviceID, try DeviceKeyPair(rawPrivateKey: stored.privateKey))
        }
        let keyPair = DeviceKeyPair()
        let stored = Stored(deviceID: UUID().uuidString, privateKey: keyPair.rawPrivateKey)
        try save(stored, service: service)
        return (stored.deviceID, keyPair)
    }

    private static func baseQuery(service: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "identity",
        ]
        #if os(macOS)
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

    /// The data-protection keychain needs a signed app with a team ID; fall
    /// back to the legacy file keychain on macOS when it is unavailable.
    private static func withKeychain<T>(_ body: (Bool) throws -> T) throws -> T {
        do {
            return try body(true)
        } catch StoreError.keychain(errSecMissingEntitlement) {
            return try body(false)
        }
    }

    private static func load(service: String) throws -> Stored? {
        try withKeychain { dataProtection in
            var query = baseQuery(service: service, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                guard let data = item as? Data, let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
                    throw StoreError.corrupt
                }
                return stored
            case errSecItemNotFound:
                return nil
            default:
                throw StoreError.keychain(status)
            }
        }
    }

    private static func save(_ stored: Stored, service: String) throws {
        let data = try JSONEncoder().encode(stored)
        try withKeychain { dataProtection in
            var query = baseQuery(service: service, dataProtection: dataProtection)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            query[kSecAttrSynchronizable as String] = false
            let status = SecItemAdd(query as CFDictionary, nil)
            guard status == errSecSuccess else { throw StoreError.keychain(status) }
        }
    }
}
#endif
