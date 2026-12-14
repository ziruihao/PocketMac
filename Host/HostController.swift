import AppKit
import Combine
import Foundation
import PocketMacCloud
import PocketMacConnectivity
import PocketMacProtocol

/// UI-facing state for the menu-bar extra. Mutated on the main thread only.
final class HostController: ObservableObject {
    @Published private(set) var status = HostSession.Status()
    @Published private(set) var hasScreenRecording = Permissions.hasScreenRecording
    @Published private(set) var hasAccessibility = Permissions.hasAccessibility
    @Published private(set) var launchAtLogin = LaunchAtLogin.isEnabled
    @Published private(set) var localAddresses: [String] = []
    @Published private(set) var cloudStatus = "Connecting to iCloud…"
    @Published private(set) var cloudReady = false
    @Published private(set) var pairedPhones: [PeerDevice] = []
    @Published private(set) var keyFingerprint: String?
    @Published private(set) var relayConfigured = false
    @Published private(set) var lastRemoteEvent: String?
    @Published var allowUnencryptedLAN: Bool {
        didSet {
            UserDefaults.standard.set(allowUnencryptedLAN, forKey: "allowUnencryptedLAN")
            applyDebugListener()
        }
    }
    @Published var portText: String {
        didSet { UserDefaults.standard.set(portText, forKey: "port") }
    }
    /// Stream the main display instead of a virtual display sized to the phone.
    @Published var mirrorMainDisplay: Bool {
        didSet {
            UserDefaults.standard.set(mirrorMainDisplay, forKey: "mirrorMainDisplay")
            session.setDisplayMode(displayMode)
        }
    }
    let virtualDisplaySupported = VirtualDisplayController.isSupported

    @Published private(set) var resolution: DisplayResolution?
    @Published private(set) var resolutionIndex = 0
    @Published private(set) var resolutionError: String?

    private let session: HostSession
    private var cloud: CloudServices?
    private var responder: RemoteSessionResponder?
    private var permissionTimer: Timer?

    private var displayMode: HostSession.DisplayMode {
        mirrorMainDisplay ? .mirrorMainDisplay : .virtualDisplay
    }

    init() {
        portText = UserDefaults.standard.string(forKey: "port") ?? String(PocketMacWire.defaultPort)
        allowUnencryptedLAN = UserDefaults.standard.bool(forKey: "allowUnencryptedLAN")
        let mirror = UserDefaults.standard.bool(forKey: "mirrorMainDisplay")
        mirrorMainDisplay = mirror
        session = HostSession(displayMode: mirror ? .mirrorMainDisplay : .virtualDisplay)
        session.onStatus = { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                let changed = self.status.displayGeneration != status.displayGeneration ||
                    self.status.virtualDisplayID != status.virtualDisplayID
                self.status = status
                if changed { self.refreshResolution() }
            }
        }
        refresh()
        // Permissions are granted in System Settings while the app runs; poll so the menu stays current.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        session.start()
        startCloud()
        applyDebugListener()
    }

    private func refreshResolution() {
        resolutionError = nil
        resolution = status.virtualDisplayID.flatMap {
            DisplayResolution(displayID: $0, width: status.streamWidth, height: status.streamHeight)
        }
        guard let resolution else { return }
        let saved = UserDefaults.standard.integer(forKey: resolution.preferenceKey)
        resolutionIndex = resolution.currentIndex ?? 0
        if let index = resolution.modes.firstIndex(where: { $0.width == saved }) {
            selectResolution(index)
        }
    }

    func selectResolution(_ index: Int) {
        guard let resolution, !mirrorMainDisplay else { return }
        guard resolution.apply(index) else {
            resolutionError = "macOS couldn’t switch resolutions."
            return
        }
        resolutionError = nil
        resolutionIndex = index
        UserDefaults.standard.set(resolution.modes[index].width, forKey: resolution.preferenceKey)
    }

    var port: UInt16 {
        UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? PocketMacWire.defaultPort
    }

    func refresh() {
        hasScreenRecording = Permissions.hasScreenRecording
        hasAccessibility = Permissions.hasAccessibility
        launchAtLogin = LaunchAtLogin.isEnabled
        localAddresses = NetworkAddresses.current()
    }

    // MARK: - iCloud pairing and remote connections

    private func startCloud() {
        let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        // The Mac idles waiting for offers, so poll more often than the phone does.
        switch CloudServices.make(name: name, platform: .mac, idlePollInterval: 10) {
        case let .failure(error):
            cloudStatus = error.description
            cloudReady = false
        case let .success(cloud):
            self.cloud = cloud
            keyFingerprint = cloud.identity.keyPair.publicKey.fingerprint
            relayConfigured = cloud.iceServers.isConfigured
            cloud.directory.onStatusChange = { [weak self] status in
                DispatchQueue.main.async {
                    self?.cloudReady = status == .ready
                    self?.cloudStatus = status == .ready ? "Reachable from your iPhone on any network" : status.description
                }
            }
            cloud.directory.onDevicesChange = { [weak self] devices in
                DispatchQueue.main.async { self?.pairedPhones = devices.filter { $0.platform == .phone } }
            }
            let responder = RemoteSessionResponder(
                identity: cloud.identity,
                signaling: cloud.directory,
                directory: cloud.directory,
                servers: cloud.iceServers,
                queue: session.queue
            )
            responder.onChannel = { [weak self] channel, _ in
                self?.session.adopt(channel)
            }
            responder.onLog = { [weak self] message in
                NSLog("PocketMac: \(message)")
                DispatchQueue.main.async { self?.lastRemoteEvent = message }
            }
            responder.start()
            self.responder = responder
            cloud.directory.start()
        }
    }

    /// Called by the app delegate for silent CloudKit pushes.
    func handleRemoteNotification(_ userInfo: [String: Any]) {
        _ = cloud?.directory.handleRemoteNotification(userInfo)
    }

    func forget(_ device: PeerDevice) {
        cloud?.directory.forget(device)
    }

    // MARK: - Debug LAN listener

    private func applyDebugListener() {
        if allowUnencryptedLAN {
            session.startDebugListener(port: port)
        } else {
            session.stopDebugListener()
        }
    }

    func restartDebugListener() {
        applyDebugListener()
    }

    // MARK: - Permissions and lifecycle

    func requestScreenRecording() {
        Permissions.requestScreenRecording()
        refresh()
    }

    func requestAccessibility() {
        Permissions.requestAccessibility()
        refresh()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
        } catch {
            NSLog("PocketMac: launch at login change failed: \(error)")
        }
        refresh()
    }

    func quit() {
        responder?.stop()
        session.stop()
        NSApp.terminate(nil)
    }
}

enum NetworkAddresses {
    /// Non-loopback IPv4/IPv6 addresses of active interfaces, for typing into the phone.
    static func current() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var results: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(truncatingIfNeeded: entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr else { continue }
            let family = address.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == UInt8(AF_INET) ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let string = String(cString: host)
            // Link-local IPv6 addresses are not reachable from other networks; skip them.
            if string.hasPrefix("fe80") { continue }
            let name = String(cString: entry.pointee.ifa_name)
            results.append("\(string)  (\(name))")
        }
        return results
    }
}
