import Foundation
import ServiceManagement
import os

/// Talks to the daemon that serves the target list, whoever started it, and
/// starts one when there is none. The daemon path is user-configurable because during development
/// the binary lives in the SwiftPM build tree.
@MainActor
final class DaemonController: ObservableObject {
    enum State: Equatable {
        case stopped
        case running(pid: Int32)
        case failed(String)
    }

    @Published var state: State = .stopped
    @Published var log: String = ""
    @Published private(set) var removingAgent = false
    /// What the daemon says about its targets; nil when none answers.
    @Published private(set) var reply: Control.Reply?

    @Published var daemonPath: String {
        didSet { UserDefaults.standard.set(daemonPath, forKey: "daemonPath") }
    }

    private var process: Process?
    private var starting = false
    private let config: URL
    private var socket: URL { Control.path(besides: config) }
    private let logger = Logger(subsystem: "com.taunais.iscsikit", category: "DaemonController")

    /// `preview`: a fixed answer, and no daemon.
    init(config: URL = TargetStore.configPath, preview: Control.Reply? = nil) {
        self.config = config
        reply = preview
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/iSCSIKitDaemon.app/Contents/MacOS/iSCSIKitDaemon").path
        let fallback = FileManager.default.isExecutableFile(atPath: bundled)
            ? bundled
            : "/opt/homebrew/bin/iscsikitd"
        // A saved path from an older build can point at a daemon that no
        // longer exists (the CLI moved into the nested bundle); never let a
        // stale preference shadow a working default.
        if let saved = UserDefaults.standard.string(forKey: "daemonPath"),
           FileManager.default.isExecutableFile(atPath: saved) {
            daemonPath = saved
        } else {
            daemonPath = fallback
        }
        guard preview == nil else { return }
        Task { [weak self] in
            while let self {
                await self.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: - Targets

    var isRunning: Bool { reply != nil || process != nil }

    func status(of target: ISCSITarget) -> Control.Target? {
        guard let key = KnownDisks.key(url: target.url) else { return nil }
        return reply?.targets.first { $0.key == key }
    }

    /// Nil: every target.
    func connect(_ target: ISCSITarget?) {
        guard let request = request(.connect, target) else { return }
        if reply == nil { start() }
        Task {
            // A daemon just started takes a moment to listen.
            for _ in 0..<40 {
                if await send(request) || process == nil { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            starting = false
        }
    }

    func disconnect(_ target: ISCSITarget) {
        guard let request = request(.disconnect, target) else { return }
        Task { await send(request) }
    }

    /// The login agent's daemon stays, with nothing connected.
    func disconnectAll() {
        guard reply != nil else { return stop() }
        Task { await send(.init(agentStatus == .enabled ? .disconnect : .stop)) }
    }

    private func request(_ command: Control.Request.Command, _ target: ISCSITarget?) -> Control.Request? {
        guard let target else { return .init(command) }
        guard let key = KnownDisks.key(url: target.url) else {
            state = .failed("The address of \(target.name) is not valid.")
            return nil
        }
        return .init(command, target: key)
    }

    @discardableResult private func send(_ request: Control.Request) async -> Bool {
        let socket = socket
        let answer = await Task.detached { try? Control.send(request, to: socket) }.value
        if answer != reply { reply = answer }
        return answer != nil
    }

    private func refresh() async {
        guard await send(.init(.status)), !starting, agentStatus != .enabled,
              let targets = reply?.targets, targets.allSatisfy({ $0.state == .disconnected }) else { return }
        // Started for the user's targets, and none is left.
        await send(.init(.stop))
    }

    // MARK: - Process

    private func start() {
        // A failed daemon must be restartable; only a live process blocks.
        guard process == nil, !removingAgent else { return }
        guard FileManager.default.isExecutableFile(atPath: daemonPath) else {
            state = .failed("daemon not found at \(daemonPath)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: daemonPath)
        // Serve from the shared config file, not a bare URL list, so mutual
        // CHAP credentials the UI stored reach the daemon (and the manual
        // path matches the login agent exactly).
        process.arguments = ["serve", "--config", config.path, "--idle"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Keep a copy of the daemon's output on disk: the in-app log is
        // truncated and lost on quit, and a support request needs the trace.
        let logFile = Self.openLogFile()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            logFile?.write(data)
            Task { @MainActor [weak self] in
                self?.log.append(text)
                if let log = self?.log, log.count > 20_000 {
                    self?.log = String(log.suffix(10_000))
                }
            }
        }
        process.terminationHandler = { [weak self] finished in
            Task { @MainActor [weak self] in
                self?.process = nil
                if finished.terminationStatus == 0 {
                    self?.state = .stopped
                } else {
                    self?.state = .failed("daemon exited with status \(finished.terminationStatus)")
                }
            }
        }

        do {
            try process.run()
            self.process = process
            starting = true
            state = .running(pid: process.processIdentifier)
            logger.info("daemon started, pid \(process.processIdentifier)")
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// ~/Library/Logs/iSCSIKit/daemon.log, truncated at each start.
    static let logURL: URL = {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/iSCSIKit", isDirectory: true)
        return logs.appendingPathComponent("daemon.log")
    }()

    private static func openLogFile() -> FileHandle? {
        let url = logURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }

    private func stop() {
        if let process {
            process.interrupt()  // SIGINT: daemon unregisters targets and exits
        } else {
            state = .stopped  // clear a failed state with no live process
        }
    }

    // MARK: - launchd agent (daemon survives app quit, starts at login)

    private let agent = SMAppService.agent(plistName: "com.taunais.iscsikit.daemon.plist")

    var agentStatus: SMAppService.Status { agent.status }

    func installAgent() {
        guard !removingAgent else { return }
        do {
            try agent.register()
            logger.info("launch agent registered")
        } catch {
            state = .failed("agent install failed: \(error.localizedDescription)")
        }
        objectWillChange.send()
    }

    func removeAgent() {
        guard !removingAgent, process == nil, agent.status == .enabled else { return }
        removingAgent = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ready = AgentShutdown.prepare()
            Task { @MainActor [self] in finishRemoval(ready) }
        }
    }

    private func finishRemoval(_ ready: Bool) {
        defer { removingAgent = false }
        guard ready, process == nil, AgentShutdown.activity() == .idle else {
            state = .failed("Could not confirm a safe stop. Close files on iSCSI disks and retry. The agent was kept.")
            return
        }
        do {
            try agent.unregister()
            state = .stopped
            logger.info("launch agent removed")
        } catch {
            state = .failed("agent removal failed: \(error.localizedDescription)")
        }
    }

    /// Sending SIGINT is asynchronous and the daemon may refuse to stop.
    func changeDriver(_ change: () -> Void) {
        guard !removingAgent, process == nil, agent.status != .enabled else { return }
        guard AgentShutdown.activity() == .idle else {
            state = .failed("Could not confirm that all iSCSI disks and clients have been removed.")
            return
        }
        change()
    }
}
