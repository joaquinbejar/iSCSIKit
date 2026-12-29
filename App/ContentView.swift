import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @StateObject private var targetStore: TargetStore
    @StateObject private var daemon: DaemonController

    @State private var newName = ""
    @State private var newURL = ""
    @State private var newUser = ""
    @State private var newPass = ""
    @State private var newMutualUser = ""
    @State private var newMutualPass = ""
    @State private var enablingWrites: ISCSITarget?
    @State private var confirmingDisk: ISCSITarget?

    init(targetStore: @autoclosure @escaping () -> TargetStore = TargetStore(),
         daemon: @autoclosure @escaping () -> DaemonController = DaemonController()) {
        _targetStore = StateObject(wrappedValue: targetStore())
        _daemon = StateObject(wrappedValue: daemon())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("iSCSIKit")
                .font(.largeTitle.bold())
            Text("Modern iSCSI initiator for Apple Silicon Macs")
                .foregroundStyle(.secondary)

            GroupBox("Driver") {
                HStack {
                    driverStatusView
                    Spacer()
                    Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
                        .disabled(driverInUse)
                        .help("Disconnect and remove the login agent before changing the driver.")
                    Button("Remove Driver") { daemon.changeDriver { extensionManager.deactivate() } }
                        .disabled(driverInUse || extensionManager.status == .unknown
                                  || extensionManager.status == .removed
                                  || extensionManager.status == .removalPendingReboot)
                        .help("Disconnect and remove the login agent before changing the driver.")
                }
                .padding(4)
            }

            GroupBox("Targets") {
                VStack(alignment: .leading, spacing: 8) {
                    if targetStore.targets.isEmpty {
                        Text("No targets configured")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(targetStore.targets) { target in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(target.name).font(.headline)
                                Text(target.displayAddress)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                connectionStatus(of: target)
                                if targetStore.isReplaced(target) {
                                    HStack {
                                        Label("Different disk or size than before: read only",
                                              systemImage: "exclamationmark.triangle")
                                            .foregroundStyle(.orange)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Button("Accept This Disk…") { confirmingDisk = target }
                                            .disabled(!canEdit(target))
                                    }
                                    .font(.caption)
                                }
                            }
                            Spacer()
                            Toggle("Allow writing", isOn: Binding(
                                get: { targetStore.allowsWrites(target) },
                                set: { allowed in
                                    if allowed { enablingWrites = target } else {
                                        targetStore.setAllowsWrites(false, for: target)
                                    }
                                }))
                                .disabled(!canEdit(target))
                                .help("Disconnect the target to change this. Needs macOS 27.3 or later.")
                            connectionButton(for: target)
                            Button(role: .destructive) {
                                targetStore.remove(target)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel("Remove \(target.name)")
                            .disabled(!canEdit(target))
                        }
                    }
                    Divider()
                    HStack {
                        TextField("Name", text: $newName)
                            .frame(width: 120)
                        TextField("iscsi://host:3260/iqn…/0", text: $newURL)
                            .font(.body.monospaced())
                    }
                    HStack {
                        TextField("CHAP user (optional)", text: $newUser)
                        SecureField("CHAP password", text: $newPass)
                    }
                    HStack {
                        TextField("Mutual CHAP user (optional)", text: $newMutualUser)
                        SecureField("Mutual CHAP password", text: $newMutualPass)
                        Button("Add") {
                            guard targetStore.add(name: newName, url: newURL,
                                                  username: newUser, password: newPass,
                                                  mutualUsername: newMutualUser,
                                                  mutualPassword: newMutualPass) else { return }
                            newName = ""; newURL = ""
                            newUser = ""; newPass = ""
                            newMutualUser = ""; newMutualPass = ""
                        }
                        .disabled(!canAdd)
                    }
                    if let problem = targetStore.problem {
                        Label(problem, systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                    }
                }
                .padding(4)
            }

            GroupBox("Daemon") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        daemonStatusView
                        Spacer()
                        Button("Connect All") { daemon.connect(nil) }
                            .disabled(daemon.removingAgent || targetStore.targets.allSatisfy { !canEdit($0) })
                        Button("Disconnect All") { daemon.disconnectAll() }
                            .disabled(!daemon.isRunning)
                    }
                    HStack {
                        Text("Path:")
                        TextField("iscsikitd path", text: $daemon.daemonPath)
                            .font(.caption.monospaced())
                    }
                    HStack {
                        agentStatusView
                        Spacer()
                        Button("Install Login Agent") { daemon.installAgent() }
                            .disabled(daemon.removingAgent || daemon.agentStatus == .enabled)
                        Button(daemon.removingAgent ? "Stopping agent…" : "Remove Agent") {
                            daemon.removeAgent()
                        }
                        .disabled(isDaemonRunning || daemon.removingAgent || daemon.agentStatus != .enabled)
                    }
                    if !daemon.log.isEmpty {
                        ScrollView {
                            Text(daemon.log)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(height: 120)
                        .background(.quaternary.opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(4)
            }
        }
        .padding(24)
        .frame(minWidth: 620, minHeight: 520)
        .onChange(of: daemon.reply) { targetStore.reloadKnownDisks() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            targetStore.reloadKnownDisks()
        }
        .confirmationDialog("Allow writing to \(enablingWrites?.name ?? "")?",
                            isPresented: isPresented($enablingWrites), presenting: enablingWrites) { target in
            Button("Allow Writing") { targetStore.setAllowsWrites(true, for: target) }
        } message: { _ in
            Text("Use this only if no other computer uses this LUN: connecting can interrupt their commands, "
                 + "and writing from two computers damages the data.")
        }
        .confirmationDialog("Accept the disk now at \(confirmingDisk?.name ?? "")?",
                            isPresented: isPresented($confirmingDisk), presenting: confirmingDisk) { target in
            Button("Accept This Disk") { targetStore.confirmReplacement(target) }
        } message: { _ in
            Text("The LUN at this address was replaced or resized since iSCSIKit first saw it. "
                 + "Accept it only if you made that change. Then connect again to write to it.")
        }
    }

    private func isPresented(_ target: Binding<ISCSITarget?>) -> Binding<Bool> {
        Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } })
    }

    /// The daemon reads a target's settings when it connects it.
    private func canEdit(_ target: ISCSITarget) -> Bool {
        guard let status = daemon.status(of: target) else { return true }
        return [.disconnected, .failed].contains(status.state)
    }

    @ViewBuilder
    private func connectionButton(for target: ISCSITarget) -> some View {
        let state = daemon.status(of: target)?.state ?? .disconnected
        if state == .disconnected {
            Button("Connect") { daemon.connect(target) }
                .disabled(daemon.removingAgent)
        } else if state == .failed {
            Button("Stop Trying") { daemon.disconnect(target) }
        } else {
            Button("Disconnect") { daemon.disconnect(target) }
                .disabled(state == .connecting || state == .disconnecting)
                .help("It stays disconnected until you connect it again, also after a restart.")
        }
    }

    @ViewBuilder
    private func connectionStatus(of target: ISCSITarget) -> some View {
        if let status = daemon.status(of: target) {
            Group {
                switch status.state {
                case .disconnected:
                    Label("Disconnected", systemImage: "circle.dashed").foregroundStyle(.secondary)
                case .connecting:
                    Label("Connecting…", systemImage: "hourglass").foregroundStyle(.secondary)
                case .disconnecting:
                    Label("Disconnecting…", systemImage: "hourglass").foregroundStyle(.secondary)
                case .reconnecting:
                    Label("Connection lost. Trying again…", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                case .connected:
                    Label(connectedText(status), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed:
                    Label("Not connected. Trying again…", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let problem = status.problem {
                    Text(status.state == .failed ? problem : "Still connected: \(problem)")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
        }
    }

    private func connectedText(_ status: Control.Target) -> String {
        let access = status.writable ? "Connected" : "Connected, read only"
        let volumes = status.volumes.map { ($0 as NSString).lastPathComponent }
        guard !volumes.isEmpty else { return status.disk.map { "\(access): \($0)" } ?? access }
        return "\(access): \(volumes.joined(separator: ", "))"
    }

    private var canAdd: Bool {
        !newName.isEmpty && newURL.hasPrefix("iscsi://")
            && newUser.isEmpty == newPass.isEmpty && newMutualUser.isEmpty == newMutualPass.isEmpty
    }

    @ViewBuilder
    private var driverStatusView: some View {
        switch extensionManager.status {
        case .unknown:
            Label("Driver not installed", systemImage: "circle.dashed")
        case .activating:
            Label("Activating…", systemImage: "hourglass")
        case .needsApproval:
            Label("Approve in System Settings › Login Items & Extensions",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .activated:
            Label("Driver active", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .removalPendingReboot:
            Label("Driver removed; macOS unloads it on the next restart (it stays listed in System Settings until then)",
                  systemImage: "arrow.counterclockwise.circle")
                .foregroundStyle(.orange)
        case .removed:
            Label("Driver removed", systemImage: "circle.dashed")
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var agentStatusView: some View {
        switch daemon.agentStatus {
        case .enabled:
            Label("Login agent installed", systemImage: "clock.badge.checkmark")
                .foregroundStyle(.green)
        case .requiresApproval:
            Label("Approve agent in System Settings › Login Items",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        default:
            Label("No login agent", systemImage: "clock")
                .foregroundStyle(.secondary)
        }
    }

    private var driverInUse: Bool {
        isDaemonRunning || daemon.removingAgent || daemon.agentStatus == .enabled
    }

    private var isDaemonRunning: Bool { daemon.isRunning }

    @ViewBuilder
    private var daemonStatusView: some View {
        if let reply = daemon.reply {
            VStack(alignment: .leading) {
                Label("Running (pid \(String(reply.pid)))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if let error = reply.error { Text("Not stopped: \(error)").font(.caption) }
            }
        } else {
            switch daemon.state {
            case .stopped:
                Label("Not running", systemImage: "circle.dashed")
            case .running:
                Label("Starting…", systemImage: "hourglass")
            case .failed(let message):
                Label(message, systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
            }
        }
    }
}

#Preview {
    // Never the user's own list: opening it moves its passwords.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("iSCSIKit-preview/targets.json")
    ContentView(targetStore: TargetStore(path: path, defaults: UserDefaults(suiteName: "iSCSIKit-preview")!),
                daemon: DaemonController(config: path, preview: Control.Reply()))
        .environmentObject(ExtensionManager())
}
