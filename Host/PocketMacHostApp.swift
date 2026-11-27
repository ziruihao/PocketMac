import SwiftUI

@main
struct PocketMacHostApp: App {
    @StateObject private var controller = HostController()

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(controller: controller)
        } label: {
            Image(systemName: controller.status.clientName == nil ? "laptopcomputer" : "laptopcomputer.and.iphone")
        }
        .menuBarExtraStyle(.window)
    }
}

struct HostMenuView: View {
    @ObservedObject var controller: HostController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PocketMac").font(.headline)

            permissionsSection
            Divider()
            connectionSection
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

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                Button(controller.status.isListening ? "Restart" : "Start") { controller.startListening() }
                if controller.status.isListening {
                    Button("Stop") { controller.stopListening() }
                }
            }

            if !controller.localAddresses.isEmpty {
                Text("Enter one of these on your iPhone:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(controller.localAddresses, id: \.self) { address in
                    Text(address)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            if let name = controller.status.clientName {
                Text("Streaming to \(name)").bold()
                if let address = controller.status.clientAddress {
                    Text(address).font(.caption).foregroundStyle(.secondary)
                }
                Text(statsLine).font(.system(.caption, design: .monospaced))
            }

            if let error = controller.status.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var statsLine: String {
        let s = controller.status
        var parts = ["\(s.streamWidth)×\(s.streamHeight)", String(format: "%.1f Mbps", Double(s.bitrate) / 1_000_000)]
        if let rtt = s.roundTripMillis { parts.append(String(format: "RTT %.0f ms", rtt)) }
        parts.append("\(s.framesSent) frames")
        return parts.joined(separator: " · ")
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
