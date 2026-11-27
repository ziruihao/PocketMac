import SwiftUI
import UIKit

final class ClientAppDelegate: NSObject, UIApplicationDelegate {
    let pairing = PairingModel()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Silent CloudKit pushes deliver the Mac's answer without waiting for the next poll.
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        completionHandler(pairing.handleRemoteNotification(userInfo) ? .newData : .noData)
    }
}

@main
struct PocketMacClientApp: App {
    @UIApplicationDelegateAdaptor(ClientAppDelegate.self) private var appDelegate
    @StateObject private var session = ClientSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if session.state == .streaming {
                    StreamScreen(session: session)
                } else {
                    ConnectView(session: session, pairing: appDelegate.pairing)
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
            if phase == .active {
                appDelegate.pairing.refresh()
            }
        }
    }
}
