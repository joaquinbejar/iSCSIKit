import SwiftUI

/// What iSCSIKit needs on this Mac, and what is still pending. It is read again
/// each time, so it goes on where it was after an approval or a restart.
struct SetupView: View {
    @ObservedObject var daemon: DaemonController
    @ObservedObject var link: CommandLink
    @EnvironmentObject private var extensionManager: ExtensionManager
    var copies = AppCopies.others()
    var isInApplications = AppCopies.isInApplications()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            app
            Divider()
            driver
            Divider()
            background
            Divider()
            command
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            link.refresh()
            if extensionManager.status != .activated { extensionManager.refreshStatus() }
        }
    }

    // MARK: -

    @ViewBuilder
    private var app: some View {
        let isAlone = copies.isEmpty
        step(isInApplications && isAlone ? .ok : .attention, String(localized: "The app"),
             !isInApplications ? String(localized: "Move iSCSIKit to the Applications folder and open it from there. macOS does not install the driver from another place.")
             : isAlone ? nil : String(localized: "There are more copies of iSCSIKit on this Mac. Keep only one, so that macOS does not open another version.")) {}
        if !isAlone {
            VStack(alignment: .leading, spacing: 6) {
                copy(Bundle.main.bundleURL, isOpen: true)
                ForEach(copies, id: \.self) { copy($0, isOpen: false) }
            }
            .padding(.leading, 28)
        }
    }

    private func copy(_ url: URL, isOpen: Bool) -> some View {
        HStack {
            Text(isOpen ? String(localized: "\(url.path) (the one open now)") : url.path)
                .lineLimit(1).truncationMode(.middle).help(url.path).textSelection(.enabled)
            Spacer()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.controlSize(.small)
        }
    }

    @ViewBuilder
    private var driver: some View {
        switch extensionManager.status {
        case .activated: step(.ok, String(localized: "The driver"), nil) {}
        case .activating: step(.busy, String(localized: "The driver"), String(localized: "Installing the driver…")) {}
        case .needsApproval:
            step(.attention, String(localized: "The driver"), String(localized: "Allow it in System Settings › General › Login Items & Extensions, and come back here.")) {
                Button("Open System Settings") { daemon.openLoginItems() }
            }
        case .removalPendingReboot:
            step(.attention, String(localized: "The driver"), String(localized: "Restart the Mac to finish removing it. Then you can install it again.")) {}
        case .unknown, .removed: step(.off, String(localized: "The driver"), installDetail) { installButton }
        case .failed(let message): step(.error, String(localized: "The driver"), message) { installButton }
        }
    }

    private var installDetail: String {
        daemon.usesDriver ? String(localized: "Disconnect all targets and turn off “Connect at login” before changing the driver.")
            : String(localized: "macOS asks you to approve it in System Settings.")
    }

    private var installButton: some View {
        Button("Install Driver") { daemon.changeDriver { extensionManager.activate() } }
            .disabled(daemon.usesDriver)
    }

    @ViewBuilder
    private var background: some View {
        if !FileManager.default.isExecutableFile(atPath: daemon.daemonPath) {
            step(.error, String(localized: "The background process"), String(localized: "It is missing. Download iSCSIKit again.")) {}
        } else if daemon.agentStatus == .requiresApproval {
            step(.attention, String(localized: "The background process"), String(localized: "Allow iSCSIKit in System Settings so that it can connect at login.")) {
                Button("Open System Settings") { daemon.openLoginItems() }
            }
        } else if daemon.agentStatus == .enabled {
            step(.ok, String(localized: "The background process"), String(localized: "It starts when you log in.")) {}
        } else {
            step(.ok, String(localized: "The background process"), String(localized: "It starts when you connect a disk. To start it when you log in, turn on “Connect at login” below the list of disks.")) {}
        }
    }

    // MARK: - Command

    @ViewBuilder
    private var command: some View {
        let title = String(localized: "The Terminal command (optional)")
        let path = link.link.path
        Group {
            switch link.state {
            case .installed:
                step(.ok, title, String(localized: "“iscsikitd” is at \(path).")) { Button("Remove") { change { await link.remove() } } }
            case .other(let old):
                step(.attention, title, String(localized: "\(path) runs another copy: \(old)")) { Button("Use This Copy") { change { await link.install() } }.disabled(!isInApplications) }
            case .foreign:
                step(.attention, title, String(localized: "There is another file at \(path), and it is not replaced.")) {}
            case .missing:
                if let homebrew = link.homebrew {
                    step(.ok, title, String(localized: "Homebrew installed “iscsikitd” at \(homebrew).")) {}
                } else {
                    step(.off, title, String(localized: "Installs “iscsikitd” at \(path). macOS may ask for an administrator password.")) {
                        Button("Install") { change { await link.install() } }
                            .disabled(!isInApplications)  // it may be a place that goes away
                    }
                }
            }
        }
        .disabled(link.isWorking)
        if let problem = link.problem { Message(.error, problem).padding(.leading, 28) }
    }

    private func change(_ body: @escaping () async -> Void) { Task { await body() } }

    private func step(_ mark: Mark, _ title: String, _ detail: String?, @ViewBuilder button: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            StatusIcon(mark: mark)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let detail { Text(detail).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            button()
        }
        .accessibilityElement(children: .contain)
    }
}
