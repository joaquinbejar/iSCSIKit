import AppKit

/// `iscsikitd` for Terminal: a link to the daemon inside this app. Nobody else's
/// file with that name is ever replaced or removed.
@MainActor
final class CommandLink: ObservableObject {
    enum State: Equatable {
        case missing
        /// It runs the daemon of this copy of the app.
        case installed
        /// A link to another copy of iSCSIKit, or to one that is gone.
        case other(String)
        case foreign
    }

    @Published private(set) var state = State.missing
    /// Where Homebrew put the same command.
    @Published private(set) var homebrew: String?
    @Published private(set) var problem: String?
    @Published private(set) var isWorking = false

    let link: URL
    private let daemon: String
    private let brewed: [String]
    private let elevate: @Sendable (_ script: String, _ arguments: [String]) -> Result

    enum Result: Sendable { case done, cancelled, failed(String) }

    init(link: URL = URL(fileURLWithPath: "/usr/local/bin/iscsikitd"), daemon: String = DaemonController.includedDaemon,
         brewed: [String] = ["/opt/homebrew/bin/iscsikitd"],
         elevate: @escaping @Sendable (String, [String]) -> Result = CommandLink.askAdministrator) {
        (self.link, self.daemon, self.brewed, self.elevate) = (link, daemon, brewed, elevate)
        refresh()
    }

    func refresh() {
        let now = Self.state(of: link.path, daemon: daemon)
        if now != state { (state, problem) = (now, nil) }
        homebrew = brewed.first { Self.state(of: $0, daemon: daemon) == .installed }
    }

    private nonisolated static let inside = "/Contents/Library/iSCSIKitDaemon.app/Contents/MacOS/iSCSIKitDaemon"

    private nonisolated static func state(of path: String, daemon: String) -> State {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return .foreign }
        if target == daemon { return .installed }
        return target.hasPrefix("/") && target.hasSuffix(inside) ? .other(target) : .foreign
    }

    func install() async {
        refresh()
        switch state {
        case .installed: problem = nil
        case .foreign: problem = String(localized: "There is another file at \(link.path), and it is not replaced.")
        // `ln` without -f fails if something appears there meanwhile.
        case .missing:
            await run(#"/bin/mkdir -p "$(/usr/bin/dirname "$1")" && /bin/ln -s "$2" "$1""#, [link.path, daemon])
        case .other(let old):
            await run(#"[ "$(/usr/bin/readlink "$1")" = "$3" ] && /bin/rm "$1" && /bin/ln -s "$2" "$1""#, [link.path, daemon, old])
        }
    }

    /// Only the one of this copy. False if it is still there.
    @discardableResult func remove() async -> Bool {
        refresh()
        guard state == .installed else { return true }
        await run(#"[ "$(/usr/bin/readlink "$1")" = "$2" ] && /bin/rm "$1""#, [link.path, daemon])
        return state != .installed
    }

    private func run(_ script: String, _ arguments: [String]) async {
        guard !isWorking else { return }
        (isWorking, problem) = (true, nil)
        defer { isWorking = false }
        let folder = link.deletingLastPathComponent().path, elevate = elevate
        let result = await Task.detached {
            access(folder, W_OK) == 0 ? Self.shell("/bin/sh", ["-c", script, "sh"] + arguments) : elevate(script, arguments)
        }.value
        refresh()
        if case .failed(let text) = result { problem = text }
    }

    /// The system's own dialog asks for the password. The arguments travel apart
    /// from the script, so no path can become a command.
    nonisolated static func askAdministrator(_ script: String, _ arguments: [String]) -> Result {
        let apple = """
            on run argv
                set command to "/bin/sh -c " & quoted form of (item 1 of argv) & " sh"
                repeat with i from 2 to count of argv
                    set command to command & " " & quoted form of (item i of argv)
                end repeat
                do shell script command with administrator privileges
            end run
            """
        return shell("/usr/bin/osascript", ["-e", apple, script] + arguments)
    }

    private nonisolated static func shell(_ tool: String, _ arguments: [String]) -> Result {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { return .failed(error.localizedDescription) }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus == 0 { return .done }
        return text.contains("-128") ? .cancelled
            : .failed(String(localized: "The command could not be changed. \(text.trimmingCharacters(in: .whitespacesAndNewlines))"))
    }
}

/// The copies of the app that macOS knows. With two, it may open the wrong one.
enum AppCopies {
    static func others(than app: URL = Bundle.main.bundleURL,
                       found: [URL] = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: "com.taunais.iscsi-initiator")) -> [URL] {
        func real(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        var seen = [real(app)]
        return found.filter {
            let path = real($0)
            guard !seen.contains(path), !path.contains("/.Trash/"), FileManager.default.fileExists(atPath: path) else { return false }
            seen.append(path)
            return true
        }
    }

    static func isInApplications(_ app: URL = Bundle.main.bundleURL) -> Bool {
        app.standardizedFileURL.path.hasPrefix("/Applications/")
    }
}
