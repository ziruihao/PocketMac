import SwiftUI
import UIKit

@main
struct PocketMacClientApp: App {
    @StateObject private var session = ClientSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if session.state == .streaming {
                    StreamScreen(session: session)
                } else {
                    ConnectView(session: session)
                }
            }
            .preferredColorScheme(.dark)
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onChange(of: scenePhase) { _, phase in
            // The display layer fails in the background; drop the session and
            // let the user reconnect rather than streaming to nowhere.
            if phase == .background, session.state != .idle {
                session.disconnect()
            }
        }
    }
}
