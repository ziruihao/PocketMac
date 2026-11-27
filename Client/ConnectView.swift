import PocketMacConnectivity
import PocketMacProtocol
import SwiftUI

struct ConnectView: View {
    @ObservedObject var session: ClientSession
    @ObservedObject var pairing: PairingModel

    @AppStorage("hostAddress") private var hostAddress = ""
    @AppStorage("hostPort") private var hostPort = String(PocketMacWire.defaultPort)
    @AppStorage("forceRelay") private var forceRelay = false
    @AppStorage("lastMacID") private var lastMacID = ""

    private var isConnecting: Bool { session.state == .connecting }

    var body: some View {
        NavigationStack {
            Form {
                macsSection

                if isConnecting {
                    Section {
                        HStack {
                            ProgressView()
                            Text(session.progressText).padding(.leading, 6)
                        }
                        Button("Cancel", role: .cancel) { session.disconnect() }
                    }
                }

                if case let .failed(reason) = session.state {
                    Section {
                        Text(reason).foregroundStyle(.red)
                    }
                }

                thisDeviceSection
                debugSection
            }
            .navigationTitle("PocketMac")
            .refreshable { pairing.refresh() }
        }
    }

    private var macsSection: some View {
        Section {
            if pairing.macs.isEmpty {
                Text(pairing.cloudReady
                     ? "No Macs yet. Install PocketMac on your Mac and sign in to the same iCloud account; it appears here automatically."
                     : pairing.cloudStatus)
                    .foregroundStyle(.secondary)
            }
            ForEach(sortedMacs) { mac in
                Button {
                    connect(to: mac)
                } label: {
                    HStack {
                        Image(systemName: "laptopcomputer")
                        VStack(alignment: .leading) {
                            Text(mac.name).foregroundStyle(.primary)
                            Text(subtitle(for: mac))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                }
                .disabled(isConnecting)
                .swipeActions {
                    Button("Forget", role: .destructive) { pairing.forget(mac) }
                }
            }
        } header: {
            Text("Your Macs")
        } footer: {
            Text("Devices on the same iCloud account pair automatically. Connections work across networks and are end-to-end encrypted.")
        }
    }

    private var thisDeviceSection: some View {
        Section {
            if let fingerprint = pairing.keyFingerprint {
                LabeledContent("Key", value: fingerprint)
                    .font(.system(.body, design: .monospaced))
            }
            LabeledContent("iCloud", value: pairing.cloudReady ? "Ready" : pairing.cloudStatus)
            LabeledContent("Relay", value: pairing.relayConfigured ? "Cloudflare TURN" : "Not configured")
        } header: {
            Text("This iPhone")
        } footer: {
            Text("Compare the key codes with the ones in your Mac's PocketMac menu to confirm the pairing.")
        }
    }

    private var debugSection: some View {
        Section {
            DisclosureGroup("Debug") {
                Toggle("Force TURN relay", isOn: $forceRelay)
                TextField("Mac address (e.g. 192.168.1.20)", text: $hostAddress)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Port", text: $hostPort)
                    .keyboardType(.numberPad)
                Button("Connect by IP (unencrypted)", action: connectByAddress)
                    .disabled(hostAddress.trimmingCharacters(in: .whitespaces).isEmpty || isConnecting)
            }
        } footer: {
            Text("Connect by IP sends plaintext UDP on your local network and needs \"Allow unencrypted LAN connections\" turned on in the Mac's Debug menu.")
        }
    }

    private var sortedMacs: [PeerDevice] {
        pairing.macs.sorted { a, b in
            if (a.id == lastMacID) != (b.id == lastMacID) { return a.id == lastMacID }
            return (a.lastSeen ?? .distantPast) > (b.lastSeen ?? .distantPast)
        }
    }

    private func subtitle(for mac: PeerDevice) -> String {
        var parts = [mac.publicKey.fingerprint]
        if let lastSeen = mac.lastSeen {
            parts.append("seen " + lastSeen.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }

    private func connect(to mac: PeerDevice) {
        guard let cloud = pairing.cloud else { return }
        lastMacID = mac.id
        session.connect(to: mac, cloud: cloud, forceRelay: forceRelay)
    }

    private func connectByAddress() {
        let port = UInt16(hostPort.trimmingCharacters(in: .whitespaces)) ?? PocketMacWire.defaultPort
        session.connect(host: hostAddress.trimmingCharacters(in: .whitespaces), port: port)
    }
}
