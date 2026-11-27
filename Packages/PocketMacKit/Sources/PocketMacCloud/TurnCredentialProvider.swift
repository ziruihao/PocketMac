import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PocketMacConnectivity

/// Fetches short-lived Cloudflare TURN credentials from the PocketMac Worker
/// and caches them until shortly before they expire. Falls back to STUN only
/// (direct connections, no relay) when the Worker is not configured or fails.
public final class TurnCredentialProvider: IceServerProvider {
    private let endpoint: URL?
    private let appToken: String?
    private let deviceID: String
    private let session: URLSession
    private let lock = NSLock()
    private var cached: (servers: IceServers, expires: Date)?
    private var _lastError: String?

    public init(workerHost: String?, appToken: String?, deviceID: String, session: URLSession = .shared) {
        if let workerHost, !workerHost.isEmpty {
            endpoint = URL(string: "https://\(workerHost)/turn-credentials")
        } else {
            endpoint = nil
        }
        self.appToken = appToken
        self.deviceID = deviceID
        self.session = session
    }

    public var isConfigured: Bool { endpoint != nil && !(appToken ?? "").isEmpty }

    /// Last fetch failure, for the UI.
    public var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastError
    }

    public func iceServers(completion: @escaping (IceServers) -> Void) {
        lock.lock()
        let cached = self.cached
        lock.unlock()
        if let cached, cached.expires.timeIntervalSinceNow > 600 {
            completion(cached.servers)
            return
        }
        guard let endpoint, let appToken, !appToken.isEmpty else {
            completion(.defaultStun)
            return
        }

        var request = URLRequest(url: endpoint, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer \(appToken)", forHTTPHeaderField: "Authorization")
        request.setValue(deviceID, forHTTPHeaderField: "X-PocketMac-Device")
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard error == nil, status == 200, let data, var parsed = try? IceServers.parse(json: data) else {
                self.record(error: error.map { "\($0.localizedDescription)" } ?? "TURN Worker returned HTTP \(status)")
                completion(.defaultStun)
                return
            }
            if parsed.servers.stun.isEmpty { parsed.servers.stun = IceServers.defaultStun.stun }
            self.lock.lock()
            self.cached = (parsed.servers, Date().addingTimeInterval(parsed.ttl ?? 3600))
            self._lastError = nil
            self.lock.unlock()
            completion(parsed.servers)
        }.resume()
    }

    private func record(error: String) {
        lock.lock()
        _lastError = error
        lock.unlock()
    }
}
