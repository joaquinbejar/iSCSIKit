import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @ObservedObject var updates: Updates

    @State private var adding = false
    @State private var enablingWrites: ISCSITarget?
    @State private var confirmingDisk: ISCSITarget?
    @State private var removing: ISCSITarget?
    @State private var restarting = false

    // In parts: as one expression it takes the compiler 18 s.
    var body: some View {
        diskDialogs
            .confirmationDialog("Remove \(removing?.name ?? "") from the list?",
                                isPresented: isPresented($removing), presenting: removing) { target in
                Button("Remove", role: .destructive) { store.remove(target) }
            } message: { _ in
                Text("The data on the NAS is not touched. The password saved for it is deleted from this Mac.")
            }
            .confirmationDialog("Restart the connections?", isPresented: $restarting) {
                Button("Restart Connections") { daemon.setConnectsAtLogin(true) }
            } message: {
                Text("To connect at login, iSCSIKit has to disconnect the disks in use now and connect them again.")
            }
    }

    private var window: some View {
        VStack(spacing: 0) {
            if extensionManager.status != .activated {
                HStack {
                    DriverStatusView()
                    Spacer()
                    if ![.activating, .needsApproval].contains(extensionManager.status) {
                        Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
                            .disabled(daemon.usesDriver)
                    }
                }
                .padding()
                Divider()
            }
            if store.targets.isEmpty {
                ContentUnavailableView {
                    Label("No Targets", systemImage: "externaldrive")
                } description: {
                    Text("Add a LUN of your NAS to use it as a disk of this Mac.")
                } actions: {
                    Button("Add Target…") { adding = true }
                }
            } else {
                List(store.targets) { row($0) }
                    .listStyle(.inset)
            }
            if let problem = problem {
                Divider()
                Label(problem, systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            if updates.available != nil {
                Divider()
                UpdateView(updates: updates).padding()
            }
            Divider()
            footer
        }
        .frame(minWidth: 560, minHeight: 380)
        .toolbar {
            Button { adding = true } label: { Label("Add Target…", systemImage: "plus") }
                .help("Add Target…")
        }
        .sheet(isPresented: $adding) { AddTargetView(store: store, daemon: daemon) }
        .onChange(of: daemon.reply?.targets.map(\.state)) { store.reloadKnownDisks() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.reloadKnownDisks()
            if extensionManager.status != .activated { extensionManager.refreshStatus() }
        }
    }

    private var diskDialogs: some View {
        window
        .confirmationDialog("Allow writing to \(enablingWrites?.name ?? "")?",
                            isPresented: isPresented($enablingWrites), presenting: enablingWrites) { target in
            Button("Allow Writing") { store.setAllowsWrites(true, for: target) }
        } message: { _ in
            Text("Use this only if no other computer uses this LUN: connecting can interrupt their commands, and writing from two computers damages the data.")
        }
        .confirmationDialog("Accept the disk now at \(confirmingDisk?.name ?? "")?",
                            isPresented: isPresented($confirmingDisk), presenting: confirmingDisk) { target in
            Button("Accept This Disk") { store.confirmReplacement(target) }
        } message: { _ in
            Text("The LUN at this address was replaced or resized since iSCSIKit first saw it. Accept it only if you made that change. Then connect again to write to it.")
        }
    }

    // MARK: - Targets

    private func row(_ target: ISCSITarget) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name).font(.headline)
                ConnectionStatusView(status: daemon.status(of: target))
                if let speed = speed(of: target) {
                    Text("Reading \(speed.read.asSpeed), writing \(speed.write.asSpeed)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if store.isReplaced(target) {
                    Label("Different disk or size than before: read only", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Accept This Disk…") { confirmingDisk = target }
                        .disabled(!canEdit(target))
                }
                Text(target.displayAddress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(target.displayAddress)
            }
            Spacer()
            Toggle("Allow writing", isOn: Binding(
                get: { store.allowsWrites(target) },
                set: { $0 ? enablingWrites = target : store.setAllowsWrites(false, for: target) }))
                .disabled(!canEdit(target))
                .help("Disconnect the target to change this. Needs macOS 27.3 or later.")
            connectionButton(for: target)
            Menu {
                ForEach(daemon.status(of: target)?.volumes ?? [], id: \.self) { path in
                    Button("Show \((path as NSString).lastPathComponent) in Finder") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    }
                }
                Button("Activity") { openWindow(value: KnownDisks.key(url: target.url) ?? "") }
                    .disabled(daemon.status(of: target)?.activity == nil)
                Button("Remove…", role: .destructive) { removing = target }
                    .disabled(!canEdit(target))
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options for \(target.name)")
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func connectionButton(for target: ISCSITarget) -> some View {
        switch daemon.status(of: target)?.state ?? .disconnected {
        case .disconnected:
            Button("Connect") { daemon.connect(target) }
                .disabled(daemon.isChangingMode || extensionManager.status != .activated)
                .accessibilityLabel("Connect \(target.name)")
        case .failed:
            Button("Stop Trying") { daemon.disconnect(target) }
        case let state:
            Button("Disconnect") { daemon.disconnect(target) }
                .disabled(state == .connecting || state == .disconnecting)
                .help("It stays disconnected until you connect it again, also after a restart.")
                .accessibilityLabel("Disconnect \(target.name)")
        }
    }

    private func speed(of target: ISCSITarget) -> Control.Speed? {
        guard let status = daemon.status(of: target), status.state == .connected else { return nil }
        return daemon.history[status.key]?.last?.speed
    }

    /// The daemon reads a target's settings when it connects it.
    private func canEdit(_ target: ISCSITarget) -> Bool {
        guard let status = daemon.status(of: target) else { return true }
        return [.disconnected, .failed].contains(status.state)
    }

    private func isPresented(_ target: Binding<ISCSITarget?>) -> Binding<Bool> {
        Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } })
    }

    // MARK: - Everything

    private var problem: String? {
        if let error = daemon.reply?.error { return DaemonController.localized(error) }
        return daemon.problem ?? store.problem
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading) {
                Toggle("Connect at login", isOn: Binding(
                    get: { daemon.agentStatus == .enabled },
                    set: { on in
                        if on, daemon.isRunning { restarting = true } else { daemon.setConnectsAtLogin(on) }
                    }))
                    .disabled(daemon.isChangingMode || store.targets.isEmpty && daemon.agentStatus != .enabled)
                    .help("Your targets connect when you log in, without opening the app. The ones you disconnect stay disconnected.")
                if daemon.isChangingMode {
                    Text("Disconnecting the disks first…").font(.caption).foregroundStyle(.secondary)
                } else if daemon.agentStatus == .requiresApproval {
                    Button("Allow iSCSIKit in System Settings › Login Items…") { daemon.openLoginItems() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            Spacer()
            Button("Connect All") { daemon.connect(nil) }
                .disabled(daemon.isChangingMode || extensionManager.status != .activated
                          || store.targets.allSatisfy { !canEdit($0) })
            Button("Disconnect All") { daemon.disconnectAll() }
                .disabled(!daemon.isRunning || daemon.isChangingMode)
        }
        .padding()
    }
}

struct ConnectionStatusView: View {
    let status: Control.Target?

    var body: some View {
        if let status {
            switch status.state {
            case .disconnected:
                Label("Disconnected", systemImage: "circle.dashed").foregroundStyle(.secondary)
            case .connecting:
                Label("Connecting…", systemImage: "hourglass").foregroundStyle(.secondary)
            case .disconnecting:
                Label("Disconnecting…", systemImage: "hourglass").foregroundStyle(.secondary)
            case .reconnecting:
                Label("Connection lost. Trying again…", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            case .connected:
                Label(status.writable ? "Connected" : "Connected, read only", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if !status.volumes.isEmpty {
                    Text("In Finder: \(status.volumes.map { ($0 as NSString).lastPathComponent }.formatted())")
                } else if let disk = status.disk {
                    Text("No volume mounted. In Disk Utility: \(disk)")
                }
            case .failed:
                Label("Not connected. Trying again…", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let problem = status.problem {
                Text(DaemonController.localized(problem)).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Label("Disconnected", systemImage: "circle.dashed").foregroundStyle(.secondary)
        }
    }
}

#Preview {
    // Never the user's own list: opening it moves its passwords.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("iSCSIKit-preview/targets.json")
    ContentView(store: TargetStore(path: path, defaults: UserDefaults(suiteName: "iSCSIKit-preview")!),
                daemon: DaemonController(config: path, preview: Control.Reply()), updates: Updates())
        .environmentObject(ExtensionManager())
}
