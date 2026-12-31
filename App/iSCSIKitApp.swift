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
    @StateObject private var updates = Updates()
    @StateObject private var installer = UpdateInstaller()

    var body: some Scene {
        Window(Text(verbatim: "iSCSIKit"), id: "main") {
            ContentView(store: store, daemon: daemon, updates: updates)
                .environmentObject(extensionManager)
                .environmentObject(installer)
                .task { await installer.finish(daemon: daemon, driver: extensionManager) }
                .task {
                    while !Task.isCancelled {
                        await updates.checkIfDue()
                        try? await Task.sleep(for: .seconds(3600))
                    }
                }
        }
        .defaultSize(width: 760, height: 520)
        WindowGroup("Activity", for: String.self) { $key in
            ActivityView(key: key ?? "", store: store, daemon: daemon)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 640, height: 380)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Settings {
            SettingsView(daemon: daemon, updates: updates)
                .environmentObject(extensionManager)
                .environmentObject(installer)
        }
    }
}
