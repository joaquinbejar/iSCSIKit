import SwiftUI

/// Where the app can be reached: at least in one place.
@MainActor
final class Presence: ObservableObject {
    static let shared = Presence()

    @Published var showsMenu: Bool {
        didSet {
            defaults.set(showsMenu, forKey: "showsMenu")
            if !showsMenu, !showsDock { showsDock = true }
        }
    }
    @Published var showsDock: Bool {
        didSet {
            defaults.set(showsDock, forKey: "showsDock")
            apply()
        }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let menu = defaults.object(forKey: "showsMenu") as? Bool ?? true
        showsMenu = menu
        showsDock = !menu || defaults.object(forKey: "showsDock") as? Bool ?? true
    }

    /// SwiftUI writes the value it already has at each update. Published, that
    /// would be another update, without end.
    var inMenuBar: Binding<Bool> {
        Binding { self.showsMenu } set: { if $0 != self.showsMenu { self.showsMenu = $0 } }
    }

    func apply() {
        guard self === Self.shared, let app = NSApp else { return }
        let policy: NSApplication.ActivationPolicy = showsDock ? .regular : .accessory
        guard app.activationPolicy() != policy else { return }
        app.setActivationPolicy(policy)
        app.activate()  // the change sends its windows to the back
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Presence.shared.apply() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Presence.shared.showsMenu
    }
}

/// The menu bar: the same disks and actions as the window.
struct DiskMenu: View {
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @ObservedObject var extensionManager: ExtensionManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let problem = daemon.reply?.error.map(DaemonController.localized) ?? daemon.problem?.text {
            Text(problem)
            Divider()
        }
        if store.targets.isEmpty { Text("No disks yet") }
        ForEach(store.targets) { disk($0) }
        Divider()
        Button("Open iSCSIKit") {
            NSApp.activate()
            openWindow(id: "main")
        }
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        Divider()
        Button("Quit iSCSIKit") { NSApp.terminate(nil) }
    }

    func line(_ target: ISCSITarget) -> String {
        store.title(target) + ": " + DiskSummary(daemon.status(of: target), isReplaced: store.isReplaced(target)).title
    }

    private func disk(_ target: ISCSITarget) -> some View {
        let status = daemon.status(of: target)
        let summary = DiskSummary(status, isReplaced: store.isReplaced(target))
        return Menu {
            Text(summary.title)
            if summary.isProblem, let detail = summary.detail { Text(detail) }
            Divider()
            ConnectionButton(target: target, name: store.title(target), daemon: daemon,
                             isDriverActive: extensionManager.status == .activated)
            ForEach(status?.volumes ?? [], id: \.self) { path in
                Button("Show \(path.volumeName) in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            }
        } label: {
            Image(systemName: summary.mark.menuSymbol)
            Text(verbatim: line(target))
        }
    }
}

extension Mark {
    fileprivate var menuSymbol: String {
        switch self {
        case .ok: "checkmark.circle"
        case .off: "circle"
        case .attention, .error: "exclamationmark.triangle"
        case .busy, .info: "ellipsis.circle"
        }
    }
}

struct ConnectionButton: View {
    let target: ISCSITarget
    let name: String
    @ObservedObject var daemon: DaemonController
    let isDriverActive: Bool

    var body: some View {
        switch daemon.status(of: target)?.state ?? .disconnected {
        case .disconnected:
            Button("Connect") { daemon.connect(target) }
                .disabled(daemon.isChangingMode || !isDriverActive)
                .accessibilityLabel("Connect \(name)")
        case .failed:
            Button("Stop Trying") { daemon.disconnect(target) }
        case let state:
            Button("Disconnect") { daemon.disconnect(target) }
                .disabled(state == .connecting || state == .disconnecting)
                .accessibilityLabel("Disconnect \(name)")
        }
    }
}
