import SwiftUI

@main
struct iOSClientApp: App {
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
        }
    }
}
