// SPDX-License-Identifier: GPL-3.0
import SwiftUI

@main
struct OffhandWiredApp: App {
    @StateObject private var server: WiredServer
    @StateObject private var relay: RelayClient

    init() {
        let server = WiredServer()
        _server = StateObject(wrappedValue: server)
        _relay = StateObject(wrappedValue: RelayClient())
        BackgroundAudio.shared.start()
        server.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(wired: server, relay: relay)
        }
    }
}
