import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @ObservedObject var daemon: DaemonController
    @ObservedObject var updates: Updates
    @State private var collecting = false
    @State private var saveProblem: String?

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
            Section("Updates") {
                Toggle("Look for a new version once a day", isOn: $updates.isAutomatic)
                HStack {
                    Button("Look Now") { Task { await updates.check() } }
                        .disabled(updates.isChecking)
                    if updates.available != nil {
                        UpdateView(updates: updates)
                    } else if let message = updates.message {
                        Text(message).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Troubleshooting") {
                Button("Save Diagnostics…") { saveDiagnostics() }
                    .disabled(collecting)
                Text("A text file with the state of the targets and the logs, to attach to a problem report. It includes the names and addresses of your targets, and no passwords.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let saveProblem { Text(saveProblem).foregroundStyle(.red) }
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

    private func saveDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "iSCSIKit-diagnostics.txt"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        let reply = daemon.reply
        collecting = true
        saveProblem = nil
        Task {
            let text = await Task.detached { Diagnostics.collect(reply: reply) }.value
            do {
                try Data(text.utf8).write(to: file, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } catch {
                saveProblem = error.localizedDescription
            }
            collecting = false
        }
    }
}

struct UpdateView: View {
    @ObservedObject var updates: Updates

    var body: some View {
        if let version = updates.available, let page = updates.page {
            HStack {
                Label("Version \(version) is available", systemImage: "arrow.down.circle")
                Spacer()
                Link("Show Download", destination: page)
            }
        }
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
