import SwiftUI

@main
enum Main {
    @MainActor static func main() {
        DriverCommand.runIfRequested()  // exits when --driver is given
        ISCSIKitApp.main()
    }
}

struct ISCSIKitApp: App {
    @StateObject private var extensionManager = ExtensionManager()
    @StateObject private var store = TargetStore()
    @StateObject private var daemon = DaemonController()

    var body: some Scene {
        Window(Text(verbatim: "iSCSIKit"), id: "main") {
            ContentView(store: store, daemon: daemon)
                .environmentObject(extensionManager)
        }
        .defaultSize(width: 680, height: 460)
        Settings {
            SettingsView(daemon: daemon)
                .environmentObject(extensionManager)
        }
    }
}
