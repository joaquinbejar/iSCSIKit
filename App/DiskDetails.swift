import SwiftUI

/// The side panel: everything about one disk, and what is seldom changed.
struct DiskDetails: View {
    let target: ISCSITarget
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    let ask: (Confirmation) -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var editing = false

    private var status: Control.Target? { daemon.status(of: target) }
    private var isReplaced: Bool { store.isReplaced(target) }
    private var canEdit: Bool { daemon.canEdit(target) }
    private var isConnected: Bool { status?.state == .connected }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                state
                if let status, let activity = status.activity {
                    activityCharts(status, activity)
                } else if [nil, .disconnected].contains(status?.state) {
                    Text("Connect this disk to see its activity.").foregroundStyle(.secondary)
                }
                Divider()
                writing
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Address").font(.headline)
                    Text(target.displayAddress)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button("Edit…") { editing = true }
                }
                .sheet(isPresented: $editing) { EditTargetView(target: target, store: store, daemon: daemon) }
                login
                NetworkPathsView(target: target, store: store, status: status, canEdit: canEdit)
                Button("Remove…", role: .destructive) { ask(.remove(target)) }
                    .foregroundStyle(canEdit ? Color.statusError : .secondary)
                    .disabled(!canEdit)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    // MARK: - State

    @ViewBuilder
    private var state: some View {
        let summary = DiskSummary(status, isReplaced: isReplaced)
        let problem = status?.problem.map(DaemonController.localized)
        VStack(alignment: .leading, spacing: 6) {
            Text(target.name).font(.title3.bold()).textSelection(.enabled)
            Message(summary.mark, isConnected && !isReplaced && status?.writable == false
                    ? String(localized: "Connected, read only") : summary.title)
        }
        if let problem { Text(problem) }
        if isConnected, let status {
            if let volumes = status.allVolumes, !volumes.isEmpty {
                self.volumes(volumes, status)
            } else if status.volumes.isEmpty {
                if let place = DiskSummary.place(status) { Text(place).foregroundStyle(.secondary) }
            } else {
                finder(status.volumes)
            }
        }
        if isReplaced {
            // Beside another state, it needs its own heading.
            if status.map({ ![.connected, .disconnected].contains($0.state) }) ?? false {
                Divider()
                Message(.attention, String(localized: "Different disk or size than before"))
            }
            if canEdit {
                Text("It is read only until you accept the disk that is there now.")
            } else {
                Text("Read only. Disconnect it to accept the new disk.")
            }
            Button("Accept This Disk…") { ask(.accept(target)) }.disabled(!canEdit)
        }
    }

    private func volumes(_ volumes: [Control.Volume], _ status: Control.Target) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Volumes").font(.headline)
            ForEach(volumes) { volume in
                VolumeRow(volume: volume, isBusy: status.changingVolume != nil, canChange: isConnected) {
                    daemon.setMounted($0, volume, of: target)
                }
            }
            if let problem = status.volumeProblem { Message(.attention, DaemonController.localized(problem)) }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func finder(_ volumes: [String]) -> some View {
        if volumes.count == 1 {
            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: volumes[0])) }
        } else {
            Menu("Show in Finder") {
                ForEach(volumes, id: \.self) { path in
                    Button(path.volumeName) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                }
            }
            .fixedSize()
        }
    }

    // MARK: - Activity

    @ViewBuilder
    private func activityCharts(_ status: Control.Target, _ activity: Control.Activity) -> some View {
        HStack {
            Text("Activity").font(.headline)
            Spacer()
            Button("Open in a Window") { openWindow(value: status.key) }.buttonStyle(.link)
        }
        ActivityCharts(samples: daemon.history[status.key] ?? [])
        Divider()
        ActivityTotals(activity: activity)
    }

    // MARK: - Login

    private var login: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("When you log in").font(.headline)
            Picker("When you log in", selection: Binding(get: { target.connectsAtLogin },
                                                         set: { store.setConnectsAtLogin($0, for: target) })) {
                Text("As you left it").tag(Bool?.none)
                Text("Connect").tag(Bool?.some(true))
                Text("Do not connect").tag(Bool?.some(false))
            }
            .labelsHidden()
            .fixedSize()
            Group {
                if daemon.agentStatus == .enabled {
                    Text("It does not change the connection you have now.")
                } else {
                    Text("It needs “Connect at login”, below the list of disks.")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Writing

    @ViewBuilder
    private var writing: some View {
        let allowed = store.allowsWrites(target)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { allowed },
                set: { $0 ? ask(.allowWriting(target)) : store.setAllowsWrites(false, for: target) })) {
                Text("Allow writing").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!canEdit)
            if allowed, isConnected, status?.writable == false {
                Message(.attention, String(localized: "Writing is allowed, but this disk is connected as read only."))
                if isReplaced {
                    Text("It is not the same disk or size as before. Disconnect it, accept the new disk and connect it again.")
                } else if !Self.canSystemWrite {
                    Text("This Mac has an earlier version than macOS 27.3, which writing needs.")
                }
            }
            Group {
                if canEdit {
                    Text("Off by default. Turn it on only if no other computer uses this LUN. Needs macOS 27.3 or later.")
                } else {
                    Text("Disconnect the disk to change this. Needs macOS 27.3 or later.")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    /// As in the daemon's ReadOnlyPolicy.
    static let canSystemWrite = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
}
