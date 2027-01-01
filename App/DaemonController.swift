import AppKit
import ServiceManagement
import os

/// Talks to the daemon that serves the target list, whoever started it, and
/// starts one when there is none.
@MainActor
final class DaemonController: ObservableObject {
    /// What the daemon says about its targets; nil when none answers.
    @Published private(set) var reply: Control.Reply?
    /// The last five minutes of each connected target, by key.
    @Published private(set) var history: [String: [Sample]] = [:]
    /// The last thing that went wrong with the daemon itself.
    @Published private(set) var problem: Problem?
    /// Turning "Connect at login" on or off: the disks are being let go.
    @Published private(set) var isChangingMode = false

    @Published var daemonPath: String {
        didSet { UserDefaults.standard.set(daemonPath, forKey: "daemonPath") }
    }

    struct Problem: Equatable {
        let text: String
        /// The daemon ended by itself: its log says more.
        var isStop = false
    }

    struct Sample: Identifiable, Equatable {
        let time: UInt64
        let date: Date
        let speed: Control.Speed
        var id: UInt64 { time }
    }
    nonisolated static let historyLength: TimeInterval = 300

    private var process: Process?
    private var starting = false
    private let config: URL
    private var socket: URL { Control.path(besides: config) }
    private let logger = Logger(subsystem: "com.taunais.iscsikit", category: "DaemonController")

    static var includedDaemon: String {
        Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Library/iSCSIKitDaemon.app/Contents/MacOS/iSCSIKitDaemon").path
    }

    /// `preview`: a fixed answer, and no daemon.
    init(config: URL = TargetStore.configPath, daemonPath: String? = nil, preview: Control.Reply? = nil,
         history: [String: [Sample]] = [:]) {
        self.config = config
        reply = preview
        self.history = history
        // A saved path can point at a binary that no longer exists.
        let saved = UserDefaults.standard.string(forKey: "daemonPath")
        self.daemonPath = daemonPath
            ?? saved.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? Self.includedDaemon
        guard preview == nil else { return }
        Task { [weak self] in
            while let self {
                await self.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The daemon's messages are fixed English sentences: keys of our catalog.
    nonisolated static func localized(_ message: String) -> String {
        Bundle.main.localizedString(forKey: message, value: message, table: nil)
    }

    // MARK: - Targets

    var isRunning: Bool { reply != nil || process != nil }

    func status(of target: ISCSITarget) -> Control.Target? {
        guard let key = KnownDisks.key(url: target.url) else { return nil }
        return reply?.targets.first { $0.key == key }
    }

    /// The daemon reads a target's settings when it connects it.
    func canEdit(_ target: ISCSITarget) -> Bool {
        [.disconnected, .failed].contains(status(of: target)?.state ?? .disconnected)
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

    /// The others, and the connection, stay as they are.
    func setMounted(_ mounted: Bool, _ volume: Control.Volume, of target: ISCSITarget) {
        guard var request = request(mounted ? .mount : .unmount, target) else { return }
        request.volume = volume.id
        Task { await send(request) }
    }

    /// The login agent's daemon stays, with nothing connected.
    func disconnectAll() {
        guard reply != nil else { process?.interrupt(); return }
        Task { await send(.init(agentStatus == .enabled ? .disconnect : .stop)) }
    }

    private func request(_ command: Control.Request.Command, _ target: ISCSITarget?) -> Control.Request? {
        guard let target else { return .init(command) }
        guard let key = KnownDisks.key(url: target.url) else {
            problem = Problem(text: String(localized: "The address of \(target.name) is not valid."))
            return nil
        }
        return .init(command, target: key)
    }

    @discardableResult private func send(_ request: Control.Request) async -> Bool {
        let socket = socket
        let answer = await Task.detached { try? Control.send(request, to: socket) }.value
        record(answer)
        if answer != reply { reply = answer }
        return answer != nil
    }

    private func record(_ answer: Control.Reply?) {
        let now = Date()
        var next: [String: [Sample]] = [:]
        for target in answer?.targets ?? [] {
            guard let activity = target.activity else { continue }
            var samples = history[target.key] ?? []
            if let before = reply?.targets.first(where: { $0.key == target.key })?.activity {
                if before.since != activity.since {
                    samples = []
                } else if activity.time < before.time + 500_000 {
                    next[target.key] = samples  // an answer to something else, too close to the last
                    continue
                } else if let speed = Control.Speed(from: before, to: activity) {
                    samples.append(Sample(time: activity.time, date: now, speed: speed))
                }
            }
            next[target.key] = samples.filter { $0.date > now.addingTimeInterval(-Self.historyLength) }
        }
        if next != history { history = next }
    }

    private func refresh() async {
        guard await send(.init(.status)), !starting, !isChangingMode, agentStatus != .enabled,
              let targets = reply?.targets, targets.allSatisfy({ $0.state == .disconnected }) else { return }
        // Started for the user's targets, and none is left.
        await send(.init(.stop))
    }

    // MARK: - Before adding a target

    func probe(_ request: Probe.Request) async -> Probe.Reply {
        let path = daemonPath
        return await Task.detached {
            var failed = Probe.Reply()
            failed.error = "The NAS did not answer."
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["probe"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                let question = try JSONEncoder().encode(request)
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: question)
                try input.fileHandleForWriting.close()
            } catch {
                failed.error = error.localizedDescription
                return failed
            }
            // An address that nobody has can take minutes to fail.
            let limit = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: limit)
            let answer = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            limit.cancel()
            return (try? JSONDecoder().decode(Probe.Reply.self, from: answer)) ?? failed
        }.value
    }

    // MARK: - Process

    private func start() {
        // A failed daemon must be restartable; only a live process blocks.
        guard process == nil, !isChangingMode else { return }
        guard FileManager.default.isExecutableFile(atPath: daemonPath) else {
            problem = Problem(text: String(localized: "The background process is missing: \(daemonPath)"))
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: daemonPath)
        // The same file as the login agent, so both serve the same targets.
        process.arguments = ["serve", "--config", config.path, "--idle"]
        // Straight to the file: the daemon outlives the app.
        let log = Self.openLogFile() ?? FileHandle.nullDevice
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor [weak self] in
                self?.process = nil
                guard code != 0 else { return }
                self?.problem = Problem(text: Self.lastLogLine(), isStop: true)
            }
        }
        do {
            try process.run()
            self.process = process
            starting = true
            problem = nil
            logger.info("daemon started, pid \(process.processIdentifier)")
        } catch {
            problem = Problem(text: error.localizedDescription)
        }
    }

    /// ~/Library/Logs/iSCSIKit/daemon.log, truncated at each start.
    nonisolated static let logURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/iSCSIKit/daemon.log")

    static func showLogs() { NSWorkspace.shared.open(logURL.deletingLastPathComponent()) }

    private static func openLogFile() -> FileHandle? {
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        return try? FileHandle(forWritingTo: logURL)
    }

    private nonisolated static func lastLogLine() -> String {
        let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").last.map(String.init) ?? ""
    }

    // MARK: - launchd agent (connects at login, survives the app)

    private let agent = SMAppService.agent(plistName: "com.taunais.iscsikit.daemon.plist")

    var agentStatus: SMAppService.Status { agent.status }

    /// The driver must not change under a daemon or its disks.
    var usesDriver: Bool { isRunning || isChangingMode || agentStatus == .enabled }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    /// Only one daemon can use the driver, so the present one stops first. If a
    /// disk is busy nothing changes.
    func setConnectsAtLogin(_ on: Bool) {
        guard !isChangingMode else { return }
        Task { await changeMode(on) }
    }

    @discardableResult private func changeMode(_ on: Bool) async -> Bool {
        guard on != (agentStatus == .enabled) else { return true }
        guard !isChangingMode else { return false }
        isChangingMode = true
        problem = nil
        defer { isChangingMode = false }
        guard await letGo(agent: !on) else { return false }
        do {
            if on { try agent.register() } else { try await agent.unregister() }
            logger.info("login agent \(on ? "registered" : "removed")")
            return true
        } catch {
            problem = Problem(text: error.localizedDescription)
            return false
        }
    }

    /// One that macOS registered and the user never allowed.
    func removePendingAgent() async {
        if agentStatus == .requiresApproval { try? await agent.unregister() }
    }

    /// What to put back after an update.
    struct Paused: Codable, Equatable {
        var atLogin = false
        var connected: [String] = []
    }

    /// Lets every disk go and leaves no daemon, before the app is replaced. Nil,
    /// with `problem` set, if a disk is in use: nothing changes then. After it,
    /// the app ends or calls `resume`.
    func pause() async -> Paused? {
        guard !isChangingMode else { return nil }
        isChangingMode = true
        problem = nil
        let paused = Paused(atLogin: agentStatus == .enabled,
                            connected: (reply?.targets ?? []).filter { $0.state != .disconnected }.map(\.key))
        do {
            guard await letGo(agent: paused.atLogin) else {
                isChangingMode = false
                return nil
            }
            if paused.atLogin { try await agent.unregister() }
            return paused
        } catch {
            isChangingMode = false
            reconnect(paused.connected)
            problem = Problem(text: error.localizedDescription)
            return nil
        }
    }

    /// False, with `problem` set, if it does not connect at login as before.
    @discardableResult func resume(_ paused: Paused) async -> Bool {
        isChangingMode = false
        if paused.atLogin {
            guard await changeMode(true) else { return false }
            // Its daemon connects the ones for the login; the others were connected by hand.
            reconnect(paused.connected, toAgent: true)
            return true
        }
        reconnect(paused.connected)
        return true
    }

    private func reconnect(_ keys: [String], toAgent: Bool = false) {
        guard !keys.isEmpty else { return }
        if reply == nil, !toAgent { start() }
        Task {
            defer { starting = false }
            for key in keys {
                for _ in 0..<40 {
                    if await send(.init(.connect, target: key)) || process == nil && !toAgent { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    /// False, with `problem` set, if a disk is in use.
    private func letGo(agent: Bool) async -> Bool {
        // A running agent is stopped through launchd: unregistering it alone
        // could kill it during a flush.
        let ready = await agent ? Task.detached { AgentShutdown.prepare() }.value : stopAndWait()
        guard ready, process == nil, AgentShutdown.activity() == .idle else {
            problem = Problem(text: reply?.error.map(Self.localized)
                ?? String(localized: "The disks could not be disconnected. Close the files in use on them and try again."))
            return false
        }
        return true
    }

    private func stopAndWait() async -> Bool {
        guard isRunning else { return true }
        guard await send(.init(.stop)) else { return false }
        for _ in 0..<300 {
            try? await Task.sleep(for: .milliseconds(500))
            guard await send(.init(.status)) else { break }
            if reply?.error != nil { return false }
        }
        // It answers no more; the process itself ends right after.
        for _ in 0..<40 where process != nil { try? await Task.sleep(for: .milliseconds(250)) }
        return process == nil && reply == nil
    }

    /// Whether it could be asked for.
    @discardableResult func changeDriver(_ change: () -> Void) -> Bool {
        guard !usesDriver else { return false }
        guard AgentShutdown.activity() == .idle else {
            problem = Problem(text: String(localized: "A disk or a program is still using the driver."))
            return false
        }
        problem = nil
        change()
        return true
    }
}
