import SwiftUI

@main
struct MacClientApp: App {
    @State private var client = RemoteClientEngine()

    var body: some Scene {
        WindowGroup {
            Group {
                if case .connected(let hostName) = client.state {
                    MacSessionView(client: client, hostName: hostName)
                } else {
                    MacConnectView(client: client)
                }
            }
            .preferredColorScheme(.dark)
            .onOpenURL { url in
                client.applyPairingURL(url)
            }
        }
        .defaultSize(width: 1180, height: 760)
    }
}
