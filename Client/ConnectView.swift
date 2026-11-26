import PocketMacProtocol
import SwiftUI

struct ConnectView: View {
    @ObservedObject var session: ClientSession

    @AppStorage("hostAddress") private var hostAddress = ""
    @AppStorage("hostPort") private var hostPort = String(PocketMacWire.defaultPort)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Mac address (e.g. 192.168.1.20)", text: $hostAddress)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Port", text: $hostPort)
                        .keyboardType(.numberPad)
                } header: {
                    Text("Mac")
                } footer: {
                    Text("Open PocketMac on your Mac; its menu shows the addresses to use. Both devices must be able to reach each other directly over UDP.")
                }

                Section {
                    Button(action: connect) {
                        HStack {
                            Text(session.state == .connecting ? "Connecting…" : "Connect")
                            if session.state == .connecting {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(hostAddress.trimmingCharacters(in: .whitespaces).isEmpty || session.state == .connecting)

                    if session.state == .connecting {
                        Button("Cancel", role: .cancel) { session.disconnect() }
                    }
                }

                if case let .failed(reason) = session.state {
                    Section {
                        Text(reason).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("PocketMac")
        }
    }

    private func connect() {
        let port = UInt16(hostPort.trimmingCharacters(in: .whitespaces)) ?? PocketMacWire.defaultPort
        session.connect(host: hostAddress.trimmingCharacters(in: .whitespaces), port: port)
    }
}
