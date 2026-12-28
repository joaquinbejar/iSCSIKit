import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @StateObject private var targetStore: TargetStore
    @StateObject private var daemon = DaemonController()

    @State private var newName = ""
    @State private var newURL = ""
    @State private var newUser = ""
    @State private var newPass = ""
    @State private var newMutualUser = ""
    @State private var newMutualPass = ""
    @State private var enablingWrites: ISCSITarget?
    @State private var confirmingDisk: ISCSITarget?

    init(targetStore: @autoclosure @escaping () -> TargetStore = TargetStore()) {
        _targetStore = StateObject(wrappedValue: targetStore())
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
                                if targetStore.isReplaced(target) {
                                    HStack {
                                        Label("Different disk or size than before: read only",
                                              systemImage: "exclamationmark.triangle")
                                            .foregroundStyle(.orange)
                                        Button("Accept This Disk…") { confirmingDisk = target }
                                            .disabled(!canEditTargets)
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
                                .disabled(!canEditTargets)
                                .help("Applies the next time you connect. Needs macOS 27.3 or later.")
                            Button(role: .destructive) {
                                targetStore.remove(target)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel("Remove \(target.name)")
                            .disabled(!canEditTargets)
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
                        Button("Connect All") {
                            daemon.start(configPath: TargetStore.configPath)
                        }
                        .disabled(isDaemonRunning || daemon.removingAgent || targetStore.targets.isEmpty)
                        Button("Disconnect") { daemon.stop() }
                            .disabled(daemon.state == .stopped)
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
        .onChange(of: daemon.state) { targetStore.reloadKnownDisks() }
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

    /// The daemon reads the list once, when it starts.
    private var canEditTargets: Bool { daemon.state == .stopped && daemon.agentStatus != .enabled }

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

    private var isDaemonRunning: Bool {
        if case .running = daemon.state { return true }
        return false
    }

    @ViewBuilder
    private var daemonStatusView: some View {
        switch daemon.state {
        case .stopped:
            Label("Disconnected", systemImage: "circle.dashed")
        case .running(let pid):
            Label("Connected (pid \(pid))", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}

#Preview {
    // Never the user's own list: opening it moves its passwords.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("iSCSIKit-preview/targets.json")
    ContentView(targetStore: TargetStore(path: path, defaults: UserDefaults(suiteName: "iSCSIKit-preview")!))
        .environmentObject(ExtensionManager())
}
