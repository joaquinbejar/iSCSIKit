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
        WindowGroup("Activity", for: String.self) { $key in
            ActivityView(key: key ?? "", store: store, daemon: daemon)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 520, height: 460)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Settings {
            SettingsView(daemon: daemon)
                .environmentObject(extensionManager)
        }
    }
}
