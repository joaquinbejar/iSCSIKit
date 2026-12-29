import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @ObservedObject var daemon: DaemonController

    var body: some View {
        Form {
            Section("Driver") {
                DriverStatusView()
                HStack {
                    Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
                        .disabled(daemon.usesDriver)
                    Button("Remove Driver") { daemon.changeDriver { extensionManager.deactivate() } }
                        .disabled(daemon.usesDriver || [.unknown, .removed, .removalPendingReboot]
                            .contains(extensionManager.status))
                }
                if daemon.usesDriver {
                    Text("Disconnect all targets and turn off “Connect at login” before changing the driver.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Troubleshooting") {
                Button("Show Logs in Finder") {
                    NSWorkspace.shared.open(DaemonController.logURL.deletingLastPathComponent())
                }
                TextField("Background process", text: $daemon.daemonPath)
                    .font(.body.monospaced())
                    .help("For development: the iscsikitd binary to use. It does not affect “Connect at login”.")
                    .disabled(daemon.isRunning)
                Button("Use the Included One") { daemon.daemonPath = DaemonController.includedDaemon }
                    .disabled(daemon.isRunning || daemon.daemonPath == DaemonController.includedDaemon)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DriverStatusView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager

    var body: some View {
        switch extensionManager.status {
        case .unknown:
            Label("Driver not installed", systemImage: "circle.dashed")
        case .activating:
            Label("Installing the driver…", systemImage: "hourglass")
        case .needsApproval:
            Label("Approve the driver in System Settings › General › Login Items & Extensions",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .activated:
            Label("Driver active", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .removalPendingReboot:
            Label("Driver removed. macOS unloads it at the next restart, and System Settings lists it until then.",
                  systemImage: "arrow.counterclockwise.circle")
                .foregroundStyle(.orange)
        case .removed:
            Label("Driver removed", systemImage: "circle.dashed")
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}
