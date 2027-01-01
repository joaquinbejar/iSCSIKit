import SwiftUI

/// What the user has to confirm. Return always means Cancel.
enum Confirmation {
    case allowWriting(ISCSITarget), accept(ISCSITarget), remove(ISCSITarget), restart
}

/// A disk, or a volume of it.
enum RowID: Hashable {
    case disk(UUID), volume(UUID, UInt64)

    var disk: UUID {
        switch self { case .disk(let id), .volume(let id, _): id }
    }
}

struct ContentView: View {
    @EnvironmentObject private var extensionManager: ExtensionManager
    @EnvironmentObject private var installer: UpdateInstaller
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @ObservedObject var updates: Updates

    @State private var selection: RowID?
    @State private var folded: [UUID: Bool] = [:]
    @State private var showsDetails: Bool
    @State private var adding = false
    @State private var escape: Any?
    @State private var confirmation: Confirmation?
    @State private var isWide = true

    init(store: TargetStore, daemon: DaemonController, updates: Updates, details: UUID? = nil) {
        (self.store, self.daemon, self.updates) = (store, daemon, updates)
        _selection = State(initialValue: details.map(RowID.disk))
        _showsDetails = State(initialValue: details != nil)
    }

    // In parts: as one expression it takes the compiler 18 s.
    var body: some View {
        window
            .confirmationDialog(question, isPresented: Binding(get: { confirmation != nil },
                                                               set: { if !$0 { confirmation = nil } }),
                                presenting: confirmation) { asked in
                action(asked)
                Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            } message: { explanation($0) }
            .onChange(of: confirmation != nil) { _, isAsking in
                if let escape { NSEvent.removeMonitor(escape) }
                escape = isAsking ? Self.cancelWithEscape() : nil
            }
            .sheet(isPresented: $adding) { AddTargetView(store: store, daemon: daemon) }
            .onChange(of: daemon.reply?.targets.map(\.state)) { store.reloadKnownDisks() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                store.reloadKnownDisks()
                if !isDriverActive { extensionManager.refreshStatus() }
            }
    }

    /// Cancel is the default button, and a button has only one key: Return.
    private static func cancelWithEscape() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, let dialog = event.window, dialog.isSheet,
                  let cancel = dialog.defaultButtonCell else { return event }
            cancel.performClick(nil)
            return nil
        }
    }

    private var window: some View {
        VStack(spacing: 0) {
            notices
            if store.targets.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) { tree }
                    .listStyle(.inset)
                    .onGeometryChange(for: Bool.self) { $0.size.width >= 700 } action: { isWide = $0 }
            }
            // Without disks, only to turn off what is still on.
            if !store.targets.isEmpty || daemon.agentStatus == .enabled || hasUnlistedConnections {
                Divider()
                footer
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .navigationTitle(Text(verbatim: "iSCSIKit"))
        .navigationSubtitle(subtitle)
        .toolbar {
            Button { adding = true } label: { Label("Add Disk…", systemImage: "plus") }
                .help("Add Disk…")
            Toggle(isOn: Binding(get: { showsPanel }, set: { $0 ? showDetails() : (showsDetails = false) })) {
                Label("Show Details", systemImage: "sidebar.trailing")
            }
            .help("Show Details")
            .disabled(store.targets.isEmpty)
        }
        .inspector(isPresented: Binding(get: { showsPanel }, set: { showsDetails = $0 })) {
            Group {
                if let target = store.targets.first(where: { $0.id == selection?.disk }) {
                    DiskDetails(target: target, store: store, daemon: daemon) { confirmation = $0 }
                        .id(target.id)
                } else {
                    Text("Select a disk to see its details.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .inspectorColumnWidth(min: 280, ideal: 316, max: 420)
        }
    }

    private var showsPanel: Bool { showsDetails && !store.targets.isEmpty }

    private func showDetails(_ target: ISCSITarget? = nil) {
        if let target = target ?? (store.targets.count == 1 ? store.targets[0] : nil) { selection = .disk(target.id) }
        showsDetails = true
    }

    private var isDriverActive: Bool { extensionManager.status == .activated }

    private var subtitle: String {
        guard !store.targets.isEmpty else {
            return isDriverActive ? String(localized: "No disks yet") : driverTitle
        }
        let all = store.targets.count.formatted()
        let connected = store.targets.count { daemon.status(of: $0)?.state == .connected }.formatted()
        let attention = store.targets.count { summary(of: $0).needsAttention }
        switch attention {
        case 0: return String(localized: "\(connected) of \(all) connected")
        case 1: return String(localized: "\(connected) of \(all) connected, 1 needs attention")
        default: return String(localized: "\(connected) of \(all) connected, \(attention.formatted()) need attention")
        }
    }

    // MARK: - Confirmations

    private var question: Text {
        switch confirmation {
        case .allowWriting(let target): Text("Allow writing to \(title(target))?")
        case .accept(let target): Text("Accept the disk now at \(title(target))?")
        case .remove(let target): Text("Remove \(title(target)) from the list?")
        case .restart: Text("Restart the connections?")
        case nil: Text(verbatim: "")
        }
    }

    @ViewBuilder
    private func action(_ asked: Confirmation) -> some View {
        switch asked {
        case .allowWriting(let target):
            Button("Allow Writing", role: .destructive) { store.setAllowsWrites(true, for: target) }
        case .accept(let target):
            Button("Accept This Disk") { store.confirmReplacement(target) }
        case .remove(let target):
            Button("Remove", role: .destructive) {
                // It may have connected by itself since the question.
                if daemon.canEdit(target) { store.remove(target) }
            }
        case .restart:
            Button("Restart Connections") { daemon.setConnectsAtLogin(true) }
        }
    }

    private func explanation(_ asked: Confirmation) -> Text {
        switch asked {
        case .allowWriting:
            return Text("Use this only if no other computer uses this LUN: connecting can interrupt their commands, and writing from two computers damages the data.")
        case .accept(let target):
            let text = Text("The LUN at this address was replaced or resized since iSCSIKit first saw it. Accept it only if you made that change. Then connect again to write to it.")
            guard let sizes = store.sizes(of: target) else { return text }
            return Text(verbatim: sizes + "\n\n") + text
        case .remove:
            return Text("The data on the NAS is not touched. The password saved for it is deleted from this Mac.")
        case .restart:
            return Text("To connect at login, iSCSIKit has to disconnect the disks in use now and connect them again.")
        }
    }

    // MARK: - Notices

    /// With nothing set up, the steps say it instead.
    private var needsSetup: Bool { store.targets.isEmpty && [.unknown, .removed].contains(extensionManager.status) }

    @ViewBuilder
    private var notices: some View {
        let problem = daemon.reply?.error.map { DaemonController.Problem(text: DaemonController.localized($0)) }
            ?? daemon.problem ?? store.problem.map { DaemonController.Problem(text: $0) }
        if !isDriverActive && !needsSetup || problem != nil || updates.available != nil {
            VStack(spacing: 8) {
                if !isDriverActive, !needsSetup { driverNotice }
                if let problem {
                    if problem.isStop {
                        Notice(mark: .error, title: String(localized: "The background process stopped"),
                               detail: problem.text) {
                            Button("Show Logs in Finder") { DaemonController.showLogs() }
                        }
                    } else {
                        Notice(mark: .error, detail: problem.text) {}
                    }
                }
                if let version = updates.available {
                    Notice(mark: installer.phase == nil ? .info : .busy,
                           title: String(localized: "Version \(version) is available"),
                           detail: UpdateButton.detail(installer)) {
                        UpdateButton(updates: updates, daemon: daemon)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
        }
    }

    private var driverTitle: String {
        switch extensionManager.status {
        case .unknown: String(localized: "Driver not installed")
        case .activating: String(localized: "Installing the driver…")
        case .needsApproval: String(localized: "Approve the driver")
        case .activated: String(localized: "Driver active")
        case .removalPendingReboot, .removed: String(localized: "Driver removed")
        case .failed: String(localized: "The driver could not be changed")
        }
    }

    private var driverDetail: String? {
        let blocked = daemon.usesDriver
            ? String(localized: "Disconnect all targets and turn off “Connect at login” before changing the driver.") : nil
        let own: String? = switch extensionManager.status {
        case .activating, .activated: nil
        case .unknown, .removed: blocked == nil ? String(localized: "The disks cannot connect without it.") : nil
        case .needsApproval:
            String(localized: "In System Settings › General › Login Items & Extensions. The disks cannot connect until then.")
        case .removalPendingReboot:
            String(localized: "macOS unloads it at the next restart, and System Settings lists it until then.")
        case .failed(let message): message
        }
        guard canInstall, let blocked else { return own }
        return [own, blocked].compactMap { $0 }.joined(separator: "\n")
    }

    private var canInstall: Bool { ![.activating, .needsApproval, .activated].contains(extensionManager.status) }

    private var driverNotice: some View {
        let mark: Mark = switch extensionManager.status {
        case .activating: .busy
        case .failed: .error
        default: .attention
        }
        return Notice(mark: mark, title: driverTitle, detail: driverDetail) {
            if canInstall { installButton }
            if extensionManager.status == .needsApproval {
                Button("Open System Settings") { daemon.openLoginItems() }
            }
        }
    }

    private var installButton: some View {
        Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
            .disabled(daemon.usesDriver)
    }

    // MARK: - Without disks

    @ViewBuilder
    private var empty: some View {
        if needsSetup {
            VStack(alignment: .leading, spacing: 16) {
                Text("Set up iSCSIKit").font(.title3.bold())
                step("1. Install the driver", daemon.usesDriver ? driverDetail
                     : String(localized: "macOS asks you to approve it in System Settings.")) {
                    installButton.buttonStyle(.borderedProminent)
                }
                Divider()
                step("2. Add a disk", String(localized: "Add a LUN of your NAS to use it as a disk of this Mac.")) {
                    Button("Add Disk…") { adding = true }
                }
            }
            .frame(maxWidth: 520)
            .padding()
        } else {
            ContentUnavailableView {
                Label("No Disks", systemImage: "externaldrive")
            } description: {
                Text("Add a LUN of your NAS to use it as a disk of this Mac.")
            } actions: {
                Button("Add Disk…") { adding = true }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func step(_ title: LocalizedStringKey, _ detail: String?, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let detail { Text(detail).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            button()
        }
    }

    // MARK: - Disks

    private func title(_ target: ISCSITarget) -> String { store.title(target) }

    private func summary(of target: ISCSITarget) -> DiskSummary {
        DiskSummary(daemon.status(of: target), isReplaced: store.isReplaced(target))
    }

    private var tree: some View {
        ForEach(store.servers) { server in
            Section {
                ForEach(server.groups) { group in
                    // One LUN and its target are the same thing to the user.
                    if group.disks.count > 1 {
                        Text(Probe.shortName(group.id))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .help(group.id)
                            .selectionDisabled()
                            .listRowSeparator(.hidden)
                    }
                    ForEach(group.disks) { branch($0) }
                }
            } header: { Text(verbatim: server.id) }
        }
    }

    @ViewBuilder
    private func branch(_ target: ISCSITarget) -> some View {
        let status = daemon.status(of: target)
        if let volumes = status?.allVolumes, !volumes.isEmpty {
            // With only one, its disk already says where it is.
            let isOpen = Binding(get: { !(folded[target.id] ?? (volumes.count == 1)) }, set: { folded[target.id] = !$0 })
            DisclosureGroup(isExpanded: isOpen) {
                ForEach(volumes) { volume in
                    VolumeRow(volume: volume, isBusy: status?.changingVolume != nil, canChange: status?.state == .connected) {
                        daemon.setMounted($0, volume, of: target)
                    }
                    .tag(RowID.volume(target.id, volume.id))
                }
                if let problem = status?.volumeProblem {
                    Message(.attention, DaemonController.localized(problem)).selectionDisabled()
                }
            } label: { row(target) }
                .tag(RowID.disk(target.id))
        } else {
            row(target).tag(RowID.disk(target.id))
        }
    }

    private func row(_ target: ISCSITarget) -> some View {
        let status = daemon.status(of: target)
        let isInUse = [.connected, .reconnecting, .disconnecting].contains(status?.state)
        return DiskRow(name: title(target), summary: summary(of: target),
                       isWritable: isInUse ? status?.writable ?? false
                           : store.allowsWrites(target) && !store.isReplaced(target) && DiskDetails.canSystemWrite,
                       samples: status?.state == .connected && status?.activity != nil
                           ? daemon.history[status?.key ?? ""] ?? [] : nil,
                       showsChart: isWide) {
            ConnectionButton(target: target, name: title(target), daemon: daemon, isDriverActive: isDriverActive)
            menu(for: target, status)
        }
    }

    private func menu(for target: ISCSITarget, _ status: Control.Target?) -> some View {
        Menu {
            ForEach(status?.volumes ?? [], id: \.self) { path in
                Button("Show \(path.volumeName) in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            }
            Button("Show Details") { showDetails(target) }
            Button("Activity") { openWindow(value: KnownDisks.key(url: target.url) ?? "") }
                .disabled(status?.activity == nil)
            Divider()
            Button("Remove…", role: .destructive) { confirmation = .remove(target) }
                .disabled(!daemon.canEdit(target))
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .labelStyle(.iconOnly)
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More options for \(title(target))")
    }

    // MARK: - Everything

    /// No row can end these: a daemon that does not answer, or a disk taken off the list.
    private var hasUnlistedConnections: Bool {
        guard let reply = daemon.reply else { return daemon.isRunning }
        let listed = Set(store.targets.compactMap { KnownDisks.key(url: $0.url) })
        return reply.targets.contains { $0.state != .disconnected && !listed.contains($0.key) }
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Toggle("Connect at login", isOn: Binding(
                        get: { daemon.agentStatus == .enabled },
                        set: { on in
                            if on, daemon.isRunning { confirmation = .restart } else { daemon.setConnectsAtLogin(on) }
                        }))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .disabled(daemon.isChangingMode)
                    Text("Connect at login").accessibilityHidden(true)
                }
                .help("Your disks connect when you log in, without opening the app. Each one can have its own setting in its details.")
                if daemon.isChangingMode {
                    Text("Disconnecting the disks first…").font(.subheadline).foregroundStyle(.secondary)
                } else if daemon.agentStatus == .requiresApproval {
                    Button("Allow iSCSIKit in System Settings › Login Items…") { daemon.openLoginItems() }
                        .buttonStyle(.link)
                }
            }
            Spacer()
            // With one disk, its own button does the same.
            if store.targets.count > 1 {
                Button("Connect All") { daemon.connect(nil) }
                    .disabled(daemon.isChangingMode || !isDriverActive || store.targets.allSatisfy { !daemon.canEdit($0) })
            }
            if store.targets.count > 1 || hasUnlistedConnections {
                Button("Disconnect All") { daemon.disconnectAll() }
                    .disabled(!daemon.isRunning || daemon.isChangingMode)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

#Preview {
    // Never the user's own list: opening it moves its passwords.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("iSCSIKit-preview/targets.json")
    ContentView(store: TargetStore(path: path, defaults: UserDefaults(suiteName: "iSCSIKit-preview")!),
                daemon: DaemonController(config: path, preview: Control.Reply()), updates: Updates())
        .environmentObject(ExtensionManager())
        .environmentObject(UpdateInstaller())
}
