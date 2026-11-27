import AppKit
import Combine
import Foundation
import PocketMacProtocol

/// UI-facing state for the menu-bar extra. Mutated on the main thread only.
final class HostController: ObservableObject {
    @Published private(set) var status = HostSession.Status()
    @Published private(set) var hasScreenRecording = Permissions.hasScreenRecording
    @Published private(set) var hasAccessibility = Permissions.hasAccessibility
    @Published private(set) var launchAtLogin = LaunchAtLogin.isEnabled
    @Published private(set) var localAddresses: [String] = []
    @Published var portText: String {
        didSet { UserDefaults.standard.set(portText, forKey: "port") }
    }

    private let session = HostSession()
    private var permissionTimer: Timer?

    init() {
        portText = UserDefaults.standard.string(forKey: "port") ?? String(PocketMacWire.defaultPort)
        session.onStatus = { [weak self] status in
            DispatchQueue.main.async { self?.status = status }
        }
        refresh()
        // Permissions are granted in System Settings while the app runs; poll so the menu stays current.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        startListening()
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

    func startListening() {
        session.start(port: port)
    }

    func stopListening() {
        session.stop()
    }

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
