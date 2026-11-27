#if canImport(CloudKit)
import CloudKit
import Foundation
import PocketMacConnectivity
import PocketMacCrypto

/// Device registry and signaling over the user's private CloudKit database.
///
/// Everything lives in one custom zone (`PocketMac`):
/// - `Device` records (one per installed app: name, platform, X25519 public
///   key). Every device signed in to the same iCloud account sees the same
///   records, which is what pairs them automatically.
/// - `Signal` records carrying offers and answers. The recipient deletes
///   them after reading; anything older than 10 minutes is swept by whoever
///   sees it.
///
/// A zone subscription sends a silent push on every change, and each push
/// (or the idle poll, as a fallback) pulls the zone's change feed.
public final class CloudDirectory: SignalingTransport, PeerDirectory, @unchecked Sendable {
    public enum Status: Equatable {
        case starting
        case ready
        case noAccount
        case restricted
        case temporarilyUnavailable
        case failed(String)

        public var description: String {
            switch self {
            case .starting: return "Connecting to iCloud…"
            case .ready: return "Ready"
            case .noAccount: return "Sign in to iCloud to pair your devices."
            case .restricted: return "iCloud is restricted on this device."
            case .temporarilyUnavailable: return "iCloud is temporarily unavailable."
            case let .failed(reason): return "iCloud error: \(reason)"
            }
        }
    }

    enum RecordType {
        static let device = "Device"
        static let signal = "Signal"
    }

    public var onStatusChange: ((Status) -> Void)?
    public var onDevicesChange: (([PeerDevice]) -> Void)?

    private let container: CKContainer
    private let database: CKDatabase
    private let zoneID = CKRecordZone.ID(zoneName: "PocketMac", ownerName: CKCurrentUserDefaultName)
    private let identity: LocalIdentity
    private let defaults = UserDefaults.standard
    private let idlePollInterval: TimeInterval
    private let lock = NSLock()
    private var handlers: [UUID: (SignalEnvelope) -> Void] = [:]
    private var devicesByID: [String: PeerDevice] = [:]
    private var deliveredSignals: Set<String> = []
    private var status: Status = .starting
    private var fetching = false
    private var fetchAgain = false
    private var pollTimer: DispatchSourceTimer?
    private var accountObserver: NSObjectProtocol?
    private var lastPublished = Date.distantPast

    static let signalDeliveryWindow: TimeInterval = 120
    static let signalSweepAge: TimeInterval = 600
    /// Keeps `lastSeen` meaningful for an always-running Mac.
    static let republishInterval: TimeInterval = 6 * 3600

    public init(containerIdentifier: String, identity: LocalIdentity, idlePollInterval: TimeInterval) {
        container = CKContainer(identifier: containerIdentifier)
        database = container.privateCloudDatabase
        self.identity = identity
        self.idlePollInterval = idlePollInterval
    }

    deinit {
        pollTimer?.cancel()
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
    }

    public var currentStatus: Status { locked { status } }

    /// Every registered device except this one, most recently seen first.
    public var peers: [PeerDevice] {
        locked { devicesByID.values.filter { $0.id != identity.deviceID } }
            .sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
    }

    public func start() {
        if accountObserver == nil {
            accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self] _ in
                Task { await self?.bootstrap() }
            }
        }
        Task { await bootstrap() }
    }

    /// Call from the app delegate for every remote notification.
    public func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo) != nil else { return false }
        fetchChanges()
        return true
    }

    public func fetchChanges() {
        Task { await fetchChangesNow() }
    }

    /// Removes a device from the registry (e.g. an old install).
    public func forget(_ device: PeerDevice) {
        _ = locked { devicesByID.removeValue(forKey: device.id) }
        notifyDevices()
        Task { _ = try? await database.deleteRecord(withID: deviceRecordID(device.id)) }
    }

    // MARK: - SignalingTransport

    public func send(_ envelope: SignalEnvelope, completion: @escaping (Error?) -> Void) {
        let record = CKRecord(recordType: RecordType.signal, recordID: CKRecord.ID(recordName: "signal-\(UUID().uuidString)", zoneID: zoneID))
        do {
            record["payload"] = try envelope.encoded() as NSData
        } catch {
            completion(error)
            return
        }
        record["recipient"] = envelope.recipient as NSString
        record["sender"] = envelope.sender as NSString
        record["kind"] = envelope.kind.rawValue as NSString
        Task {
            do {
                _ = try await database.save(record)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    public func addHandler(id: UUID, _ handler: @escaping (SignalEnvelope) -> Void) {
        locked { handlers[id] = handler }
    }

    public func removeHandler(id: UUID) {
        locked { handlers[id] = nil }
    }

    public func pollSoon() {
        fetchChanges()
    }

    // MARK: - PeerDirectory

    public func peer(id: String, completion: @escaping (PeerDevice?) -> Void) {
        if let known = locked({ devicesByID[id] }) {
            completion(known)
            return
        }
        Task {
            if let record = try? await database.record(for: deviceRecordID(id)), let peer = Self.parseDevice(record) {
                locked { devicesByID[peer.id] = peer }
                notifyDevices()
                completion(peer)
            } else {
                completion(nil)
            }
        }
    }

    // MARK: - Setup

    private func bootstrap() async {
        setStatus(.starting)
        do {
            switch try await container.accountStatus() {
            case .available:
                break
            case .noAccount:
                setStatus(.noAccount)
                return
            case .restricted:
                setStatus(.restricted)
                return
            case .temporarilyUnavailable:
                setStatus(.temporarilyUnavailable)
                return
            case .couldNotDetermine:
                setStatus(.failed("could not determine the iCloud account status"))
                return
            @unknown default:
                setStatus(.failed("unknown iCloud account status"))
                return
            }
            try await ensureZone()
            await ensureSubscription()
            try await publishSelf()
            setStatus(.ready)
            await fetchChangesNow()
            startPolling()
        } catch {
            setStatus(.failed(Self.describe(error)))
        }
    }

    private func ensureZone() async throws {
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
    }

    /// Silent pushes are an optimization; without them the idle poll still works.
    private func ensureSubscription() async {
        let key = "PocketMac.zoneSubscriptionSaved"
        guard !defaults.bool(forKey: key) else { return }
        let subscription = CKRecordZoneSubscription(zoneID: zoneID, subscriptionID: "pocketmac-zone-changes")
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        do {
            _ = try await database.save(subscription)
            defaults.set(true, forKey: key)
        } catch {
            NSLog("PocketMac: could not save the CloudKit subscription (falling back to polling): \(error)")
        }
    }

    private func publishSelf() async throws {
        let me = identity.asPeer
        let record = CKRecord(recordType: RecordType.device, recordID: deviceRecordID(me.id))
        record["name"] = me.name as NSString
        record["platform"] = me.platform.rawValue as NSString
        record["publicKey"] = me.publicKey.rawRepresentation as NSData
        record["lastSeen"] = Date() as NSDate
        _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        locked {
            devicesByID[me.id] = me
            lastPublished = Date()
        }
    }

    private func startPolling() {
        guard locked({ pollTimer == nil }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + idlePollInterval, repeating: idlePollInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.fetchChanges() }
        timer.resume()
        locked { pollTimer = timer }
    }

    // MARK: - Change feed

    private func fetchChangesNow() async {
        let shouldRun: Bool = locked {
            if fetching {
                fetchAgain = true
                return false
            }
            fetching = true
            return true
        }
        guard shouldRun else { return }

        while true {
            locked { fetchAgain = false }
            await fetchOnce()
            let again: Bool = locked {
                if !fetchAgain { fetching = false }
                return fetchAgain
            }
            if !again { break }
        }
    }

    private func fetchOnce() async {
        guard currentStatus == .ready else { return }
        if Date().timeIntervalSince(locked({ lastPublished })) > Self.republishInterval {
            try? await publishSelf()
        }
        var token = loadToken()
        var expired: [CKRecord.ID] = []
        do {
            var moreComing = true
            while moreComing {
                let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
                for (_, result) in changes.modificationResultsByID {
                    if case let .success(modification) = result {
                        process(modification.record, expired: &expired)
                    }
                }
                for deletion in changes.deletions where deletion.recordType == RecordType.device {
                    locked { devicesByID = devicesByID.filter { deviceRecordID($0.key) != deletion.recordID } }
                    notifyDevices()
                }
                token = changes.changeToken
                saveToken(token)
                moreComing = changes.moreComing
            }
        } catch let error as CKError where error.code == .changeTokenExpired {
            saveToken(nil)
            locked { fetchAgain = true }
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            saveToken(nil)
            try? await ensureZone()
            try? await publishSelf()
        } catch {
            NSLog("PocketMac: CloudKit fetch failed: \(error)")
        }
        if !expired.isEmpty {
            _ = try? await database.modifyRecords(saving: [], deleting: expired)
        }
    }

    private func process(_ record: CKRecord, expired: inout [CKRecord.ID]) {
        switch record.recordType {
        case RecordType.device:
            guard let peer = Self.parseDevice(record) else { return }
            locked { devicesByID[peer.id] = peer }
            notifyDevices()
        case RecordType.signal:
            guard let payload = record["payload"] as? Data, let envelope = try? SignalEnvelope.decode(payload) else {
                expired.append(record.recordID)
                return
            }
            let age = Date().timeIntervalSince(record.creationDate ?? envelope.createdAt)
            if envelope.recipient == identity.deviceID {
                expired.append(record.recordID)
                let name = record.recordID.recordName
                let deliver: [(SignalEnvelope) -> Void] = locked {
                    guard age < Self.signalDeliveryWindow, deliveredSignals.insert(name).inserted else { return [] }
                    return Array(handlers.values)
                }
                for handler in deliver { handler(envelope) }
            } else if age > Self.signalSweepAge {
                expired.append(record.recordID)
            }
        default:
            break
        }
    }

    static func parseDevice(_ record: CKRecord) -> PeerDevice? {
        guard record.recordType == RecordType.device,
              record.recordID.recordName.hasPrefix("device-"),
              let name = record["name"] as? String,
              let platformRaw = record["platform"] as? String,
              let platform = PeerDevice.Platform(rawValue: platformRaw),
              let keyData = record["publicKey"] as? Data,
              let key = try? DevicePublicKey(rawRepresentation: keyData) else { return nil }
        let id = String(record.recordID.recordName.dropFirst("device-".count))
        return PeerDevice(id: id, name: name, platform: platform, publicKey: key, lastSeen: record["lastSeen"] as? Date)
    }

    // MARK: - Helpers

    private func deviceRecordID(_ id: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "device-\(id)", zoneID: zoneID)
    }

    private var tokenKey: String { "PocketMac.zoneChangeToken.\(container.containerIdentifier ?? "")" }

    private func loadToken() -> CKServerChangeToken? {
        guard let data = defaults.data(forKey: tokenKey) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveToken(_ token: CKServerChangeToken?) {
        if let token, let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
            defaults.set(data, forKey: tokenKey)
        } else {
            defaults.removeObject(forKey: tokenKey)
        }
    }

    private func setStatus(_ newStatus: Status) {
        let changed: Bool = locked {
            guard status != newStatus else { return false }
            status = newStatus
            return true
        }
        if changed { onStatusChange?(newStatus) }
    }

    private func notifyDevices() {
        onDevicesChange?(peers)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? CKError {
            switch error.code {
            case .notAuthenticated: return "not signed in to iCloud"
            case .networkUnavailable, .networkFailure: return "no network connection"
            case .quotaExceeded: return "iCloud storage is full"
            case .badContainer, .missingEntitlement:
                return "the CloudKit container is not set up for this build (see README: CloudKit setup)"
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }
}
#endif
