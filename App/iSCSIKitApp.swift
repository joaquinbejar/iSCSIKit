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

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(extensionManager)
        }
        .windowResizability(.contentSize)
    }
}
