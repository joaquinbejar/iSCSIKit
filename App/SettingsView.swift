import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @EnvironmentObject private var installer: UpdateInstaller
    @ObservedObject var daemon: DaemonController
    @ObservedObject var updates: Updates
    @ObservedObject var removal: Removal
    let removalSteps: Removal.Steps
    @EnvironmentObject private var link: CommandLink
    @State private var showsSetup = false
    @State private var removing = false
    @ObservedObject var presence = Presence.shared
    @State private var collecting = false
    @State private var saveProblem: String?

    var body: some View {
        Form {
            Section("Installation") {
                HStack {
                    Button("Check the Installation…") { showsSetup = true }
                    Button("Remove iSCSIKit…", role: .destructive) { removing = true }
                }
                .sheet(isPresented: $showsSetup) {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Installation").font(.title3.bold())
                        SetupView(daemon: daemon, link: link)
                        HStack {
                            Spacer()
                            Button("Done") { showsSetup = false }.keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(20)
                    .frame(width: 560)
                }
                .sheet(isPresented: $removing) { RemovalView(removal: removal, steps: removalSteps) }
            }
            Section("Driver") {
                DriverStatusView()
                HStack {
                    Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
                        .disabled(daemon.usesDriver)
                    Button("Remove Driver", role: .destructive) { daemon.changeDriver { extensionManager.deactivate() } }
                        .disabled(daemon.usesDriver || [.unknown, .removed, .removalPendingReboot]
                            .contains(extensionManager.status))
                }
                if daemon.usesDriver {
                    Text("Disconnect all targets and turn off “Connect at login” before changing the driver.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Where it appears") {
                Toggle("Show in the menu bar", isOn: $presence.showsMenu)
                Toggle("Show in the Dock", isOn: $presence.showsDock)
                    .disabled(!presence.showsMenu)
                Text("The menu bar lets you connect and disconnect disks with the window closed. Without it, the app stays in the Dock.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Section("Updates") {
                Toggle("Look for a new version once a day", isOn: $updates.isAutomatic)
                HStack {
                    Button("Look Now") { Task { await updates.check() } }
                        .disabled(updates.isChecking)
                    if let version = updates.available {
                        Message(installer.phase == nil ? .info : .busy, UpdateButton.detail(installer)
                                ?? String(localized: "Version \(version) is available"))
                        Spacer()
                        UpdateButton(updates: updates, daemon: daemon)
                    } else if let message = updates.message {
                        Text(message).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Troubleshooting") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button("Save Diagnostics…") { saveDiagnostics() }
                            .disabled(collecting)
                        if collecting { Message(.busy, String(localized: "Saving the diagnostics…")) }
                    }
                    Text("A text file with the state of the targets and the logs, to attach to a problem report. It includes the names and addresses of your targets, and no passwords.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let saveProblem { Message(.error, saveProblem) }
                }
                Button("Show Logs in Finder") { DaemonController.showLogs() }
                DisclosureGroup("For development") {
                    TextField("Background process", text: $daemon.daemonPath)
                        .disabled(daemon.isRunning)
                    Text("iscsikitd binary to use. It does not affect “Connect at login”.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Use the Included One") { daemon.daemonPath = DaemonController.includedDaemon }
                        .disabled(daemon.isRunning || daemon.daemonPath == DaemonController.includedDaemon)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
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

/// What to do about a new version, and how it goes.
struct UpdateButton: View {
    @ObservedObject var updates: Updates
    @ObservedObject var daemon: DaemonController
    @EnvironmentObject private var installer: UpdateInstaller
    @State private var asking = false

    var body: some View {
        if let version = updates.available, let page = updates.page {
            HStack {
                if installer.phase == nil, installer.canInstall {
                    Button(installer.problem == nil ? "Install…" : "Try Again…") { asking = true }
                        .disabled(daemon.isChangingMode)
                        .confirmationDialog("Install version \(version)?", isPresented: $asking) {
                            Button("Install and Reopen") { Task { await installer.install(version, daemon: daemon) } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("iSCSIKit disconnects the disks, replaces the app and opens it again. Then it connects them again. Close the files that you have open on them first.")
                        }
                }
                if installer.phase == nil, !installer.canInstall || installer.problem != nil {
                    Button("Show Download") { NSWorkspace.shared.open(page) }
                }
            }
        }
    }

    static func detail(_ installer: UpdateInstaller) -> String? {
        switch installer.phase {
        case .downloading: String(localized: "Downloading it…")
        case .checking: String(localized: "Checking its signature…")
        case .disconnecting: String(localized: "Disconnecting the disks first…")
        case .replacing: String(localized: "Replacing the app…")
        case nil: installer.problem ?? (installer.canInstall ? nil
            : String(localized: "Before you replace the app, disconnect all the disks and turn off “Connect at login”."))
        }
    }
}

struct DriverStatusView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager

    var body: some View {
        switch extensionManager.status {
        case .unknown:
            Message(.off, String(localized: "Driver not installed"))
        case .activating:
            Message(.busy, String(localized: "Installing the driver…"))
        case .needsApproval:
            Message(.attention, String(localized: "Approve the driver in System Settings › General › Login Items & Extensions"))
        case .activated:
            Message(.ok, String(localized: "Driver active"))
        case .removalPendingReboot:
            Message(.attention, String(localized: "Driver removed. macOS unloads it at the next restart, and System Settings lists it until then."))
        case .removed:
            Message(.off, String(localized: "Driver removed"))
        case .failed(let message):
            Message(.error, message)
        }
    }
}
