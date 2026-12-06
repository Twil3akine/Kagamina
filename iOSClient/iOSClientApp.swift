import SwiftUI
import UIKit

@MainActor
final class OrientationManager {
    static let shared = OrientationManager()
    var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown

    func setLandscape(_ landscape: Bool) {
        orientationLock = landscape ? .landscape : .portrait
        requestGeometryUpdate(landscape ? .landscapeRight : .portrait)
    }

    func unlockAll() {
        orientationLock = .allButUpsideDown
        requestGeometryUpdate(.allButUpsideDown)
    }

    private func requestGeometryUpdate(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated {
            OrientationManager.shared.orientationLock
        }
    }
}

@main
struct iOSClientApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var client = RemoteClientEngine()

    var body: some Scene {
        WindowGroup {
            Group {
                if case .connected(let hostName) = client.state {
                    RemoteSessionView(client: client, hostName: hostName)
                } else {
                    ConnectView(client: client)
                }
            }
            .preferredColorScheme(.dark)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    client.handleSceneDidBecomeActive()
                }
            }
            .onOpenURL { url in
                client.applyPairingURL(url)
            }
        }
    }
}
