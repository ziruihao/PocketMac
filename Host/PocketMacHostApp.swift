import AppKit
import PocketMacConnectivity
import SwiftUI

final class HostAppDelegate: NSObject, NSApplicationDelegate {
    let controller = HostController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Silent CloudKit pushes wake signaling as soon as the iPhone sends an offer.
        NSApp.registerForRemoteNotifications()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        controller.handleRemoteNotification(userInfo)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("PocketMac: push registration failed, relying on polling: \(error)")
    }
}

@main
struct PocketMacHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(controller: appDelegate.controller)
        } label: {
            HostMenuLabel(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)
    }
}

struct HostMenuLabel: View {
    @ObservedObject var controller: HostController

    var body: some View {
        Image(systemName: controller.status.clientName == nil ? "laptopcomputer" : "laptopcomputer.and.iphone")
    }
}

struct HostMenuView: View {
    @ObservedObject var controller: HostController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PocketMac").font(.headline)

            permissionsSection
            Divider()
            cloudSection
            Divider()
            streamingSection
            debugSection
            Divider()
            displaySection
            Divider()

            Toggle("Launch at login", isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.setLaunchAtLogin($0) }
            ))

            HStack {
                Spacer()
                Button("Quit PocketMac") { controller.quit() }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { controller.refresh() }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions").font(.subheadline).foregroundStyle(.secondary)
            PermissionRow(
                title: "Screen Recording",
                granted: controller.hasScreenRecording,
                action: controller.requestScreenRecording
            )
            PermissionRow(
                title: "Accessibility (input control)",
                granted: controller.hasAccessibility,
                action: controller.requestAccessibility
            )
            if !controller.hasScreenRecording {
                Text("After granting Screen Recording, quit and reopen PocketMac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cloudSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("iCloud").font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .top) {
                Circle()
                    .fill(controller.cloudReady ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                    .padding(.top, 4)
                Text(controller.cloudStatus)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fingerprint = controller.keyFingerprint {
                Text("This Mac's key: \(fingerprint)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if controller.cloudReady && !controller.relayConfigured {
                Text("No TURN relay configured: connections work when a direct path exists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if controller.pairedPhones.isEmpty {
                if controller.cloudReady {
                    Text("Open PocketMac on an iPhone signed in to the same iCloud account to pair it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Paired iPhones").font(.caption).foregroundStyle(.secondary)
                ForEach(controller.pairedPhones) { phone in
                    HStack {
                        Image(systemName: "iphone")
                        VStack(alignment: .leading) {
                            Text(phone.name)
                            Text(phone.publicKey.fingerprint)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget") { controller.forget(phone) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var streamingSection: some View {
        if let name = controller.status.clientName {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: controller.status.clientEncrypted ? "lock.fill" : "lock.open.fill")
                        .foregroundStyle(controller.status.clientEncrypted ? Color.green : Color.orange)
                    Text("Streaming to \(name)").bold()
                }
                if let address = controller.status.clientAddress {
                    Text(address).font(.caption).foregroundStyle(.secondary)
                }
                Text(statsLine).font(.system(.caption, design: .monospaced))
            }
            Divider()
        }
        if let error = controller.status.lastError {
            Text(error).font(.caption).foregroundStyle(.red)
        }
    }

    private var debugSection: some View {
        DisclosureGroup("Debug") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Allow unencrypted LAN connections", isOn: $controller.allowUnencryptedLAN)
                if controller.allowUnencryptedLAN {
                    HStack {
                        Circle()
                            .fill(controller.status.isListening ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(controller.status.isListening ? "Listening on UDP \(controller.status.port)" : "Not listening")
                    }
                    HStack {
                        Text("Port")
                        TextField("Port", text: $controller.portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Button("Restart") { controller.restartDebugListener() }
                    }
                    if !controller.localAddresses.isEmpty {
                        Text("Enter one of these in the iPhone's debug section:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(controller.localAddresses, id: \.self) { address in
                            Text(address)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    Text("Traffic in this mode is not encrypted. Use it only on networks you trust.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let event = controller.lastRemoteEvent {
                    Text("Last remote event: \(event)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
    }

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Display").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Mirror main display", isOn: Binding(
                get: { controller.mirrorMainDisplay || !controller.virtualDisplaySupported },
                set: { controller.mirrorMainDisplay = $0 }
            ))
                .disabled(!controller.virtualDisplaySupported)
            Text(displayCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let resolution = controller.resolution, !controller.mirrorMainDisplay,
               resolution.modes.count > 1 {
                ResolutionSlider(controller: controller, resolution: resolution)
                    .id(controller.status.displayGeneration)
            } else if let description = controller.status.displayDescription {
                Text(description).font(.system(.caption, design: .monospaced))
            }
        }
    }

    private var displayCaption: String {
        if !controller.virtualDisplaySupported {
            return "Virtual displays aren't available on this version of macOS, so PocketMac mirrors the main display."
        }
        return controller.mirrorMainDisplay
            ? "The phone shows your main display, letterboxed to fit."
            : "The phone gets its own virtual display sized to its screen. Drag windows onto it, or turn this on to mirror the main display."
    }

    private var statsLine: String {
        let s = controller.status
        var parts = ["\(s.streamWidth)×\(s.streamHeight)", String(format: "%.1f Mbps", Double(s.bitrate) / 1_000_000)]
        if let rtt = s.roundTripMillis { parts.append(String(format: "RTT %.0f ms", rtt)) }
        parts.append("\(s.framesSent) frames")
        return parts.joined(separator: " · ")
    }
}

private struct ResolutionSlider: View {
    @ObservedObject var controller: HostController
    let resolution: DisplayResolution
    @State private var preview: Int?
    @State private var dragging = false

    var body: some View {
        let index = min(preview ?? controller.resolutionIndex, resolution.modes.count - 1)
        let label = DisplayResolution.label(resolution.modes[index])
        VStack(spacing: 3) {
            HStack {
                Text("Resolution")
                Spacer()
                Text(label).monospacedDigit()
            }
            Slider(value: Binding(
                get: { Double(index) },
                set: { value in
                    if dragging { preview = Int(value.rounded()) }
                    else { controller.selectResolution(Int(value.rounded())) }
                }
            ), in: 0...Double(resolution.modes.count - 1), step: 1) { editing in
                dragging = editing
                if !editing, let preview {
                    controller.selectResolution(preview)
                    self.preview = nil
                }
            }
            .accessibilityLabel("Virtual display resolution")
            .accessibilityValue(label)
            HStack {
                Text("Larger text")
                Spacer()
                Text("More space")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let error = controller.resolutionError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            Text(title)
            Spacer()
            if !granted {
                Button("Grant…", action: action)
            }
        }
    }
}
