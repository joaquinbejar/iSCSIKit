import SwiftUI

/// Takes everything off this Mac except the app itself, in the only safe order:
/// the disks, the login agent, the command, the driver, and last the data.
@MainActor
final class Removal: ObservableObject {
    enum Phase: Equatable { case disconnecting, driver, data, done(needsRestart: Bool) }

    @Published private(set) var phase: Phase?
    @Published private(set) var problem: String?

    struct Steps {
        /// Nil, and nothing changed, if a disk is in use.
        var pause: () async -> DaemonController.Paused?
        var resume: (DaemonController.Paused) async -> Void
        var removeLink: () async -> Bool
        /// How it ended.
        var removeDriver: () async -> ExtensionManager.Status
        /// What could not be deleted.
        var deleteData: () -> String?
        var reason: () -> String?
    }

    static func steps(_ daemon: DaemonController, _ driver: ExtensionManager, _ link: CommandLink, _ store: TargetStore) -> Steps {
        Steps(pause: { await daemon.pause() }, resume: { await daemon.resume($0) }, removeLink: { await link.remove() },
              removeDriver: {
                  await daemon.removePendingAgent()
                  guard ![.unknown, .removed, .removalPendingReboot].contains(driver.status) else { return driver.status }
                  driver.deactivate()
                  while driver.isDeactivating { try? await Task.sleep(for: .milliseconds(250)) }
                  return driver.status
              }, deleteData: { store.deleteEverything() }, reason: { daemon.problem?.text })
    }

    func run(_ steps: Steps, deletesData: Bool) async {
        guard phase == nil else { return }
        problem = nil
        phase = .disconnecting
        guard let paused = await steps.pause() else {
            problem = steps.reason()
            phase = nil
            return
        }
        phase = .driver
        guard await steps.removeLink() else {
            problem = String(localized: "The Terminal command was not removed, so nothing else was.")
            await steps.resume(paused)
            phase = nil
            return
        }
        let driver = await steps.removeDriver()
        if case .failed(let text) = driver {
            problem = text
            await steps.resume(paused)
            phase = nil
            return
        }
        if deletesData {
            phase = .data
            problem = steps.deleteData()
        }
        phase = .done(needsRestart: driver == .removalPendingReboot)
    }
}

struct RemovalView: View {
    @ObservedObject var removal: Removal
    let steps: Removal.Steps
    @State private var deletesData = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Remove iSCSIKit from this Mac").font(.title3.bold())
            if case .done(let needsRestart) = removal.phase {
                Message(.ok, String(localized: "iSCSIKit is no longer set up on this Mac."))
                if let problem = removal.problem { Message(.attention, problem) }
                if needsRestart { Text("macOS unloads the driver at the next restart.") }
                Text("Now move the app to the Trash. If you installed it with Homebrew, run “brew uninstall iscsikit” instead.")
                HStack {
                    Spacer()
                    Button("Show the App in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Button("Quit iSCSIKit") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("It disconnects the disks, and removes the login item, the Terminal command and the driver. The data on the NAS is not touched. Close the files that you have open on the disks first.")
                Toggle("Also delete the list of disks and their passwords", isOn: $deletesData)
                    .disabled(removal.phase != nil)
                if let problem = removal.problem { Message(.error, problem) }
                HStack {
                    if let doing { Message(.busy, doing) }
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(removal.phase != nil)
                    Button("Remove", role: .destructive) { Task { await removal.run(steps, deletesData: deletesData) } }
                        .disabled(removal.phase != nil)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(removal.phase != nil)
    }

    private var doing: String? {
        switch removal.phase {
        case .disconnecting: String(localized: "Disconnecting the disks first…")
        case .driver: String(localized: "Removing the driver…")
        case .data: String(localized: "Deleting the list of disks…")
        case .done, nil: nil
        }
    }
}
