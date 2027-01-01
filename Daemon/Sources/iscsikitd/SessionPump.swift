import CISCSIKitShared
import Foundation
import IOKit
import IOKit.pwr_mgt
import ISCSIKitCore

// IOKit power messages are C macros, invisible to Swift. Values from
// IOKit/IOMessage.h: iokit_common_msg(0x270|0x280|0x300).
private let kMessageCanSystemSleep: natural_t = 0xE000_0270
private let kMessageSystemWillSleep: natural_t = 0xE000_0280
private let kMessageSystemHasPoweredOn: natural_t = 0xE000_0300

/// sysexits EX_TEMPFAIL: launchd starts the daemon again.
private let kExitRestart: Int32 = 75

/// Moves SCSI tasks between the dext and one iSCSI session per target.
///
/// Threads: `dextQueue` takes tasks from the dext and hands each to its
/// session's own queue; everything about a session, completions included,
/// happens there, so one target logging in again does not hold up the others.
/// The trace has its own queue because it waits for the disk.
final class SessionPump: @unchecked Sendable {
    private final class Session: @unchecked Sendable {
        let targetID: UInt64
        /// Every way to the LUN. They differ only in the address and interface.
        let urls: [Initiator.TargetURL]
        let paths: MultipathTransport.Paths  // only on `queue`
        var working: Set<Int> = []           // of `urls`, under the pump's lock
        var url: Initiator.TargetURL { urls[0] }
        let queue: DispatchQueue
        var worker: SessionWorker!  // only on `queue`
        var timer: DispatchSourceTimer?
        var identity: UInt64 = 0  // of the LUN found at the first login
        var size: UInt64 = 0  // its bytes
        var allowWrites: Bool     // set before any task is served
        var online = false        // under the pump's lock
        var activity = Control.Activity(since: Date(), time: 0)  // under the pump's lock
        var outage: Outage?       // under the pump's lock

        struct Outage {
            var start: UInt64
            var end: UInt64?
            var hadVolumes: Bool?  // nil: macOS has not said
        }

        init(targetID: UInt64, urls: [Initiator.TargetURL], allowWrites: Bool) {
            self.allowWrites = allowWrites
            self.targetID = targetID
            self.urls = urls
            paths = .init(count: urls.count)
            queue = DispatchQueue(label: "com.taunais.iscsikit.session.\(targetID)")
        }
    }

    private let dextQueue = DispatchQueue(label: "com.taunais.iscsikit.dext")
    private let traceQueue = DispatchQueue(label: "com.taunais.iscsikit.trace")
    // Only this queue may wait for the disk the trace is on: that disk can be
    // stuck because of us, and the counters must still come out then.
    private let traceFileQueue = DispatchQueue(label: "com.taunais.iscsikit.tracefile")
    private let statsQueue = DispatchQueue(label: "com.taunais.iscsikit.stats")
    private let stopQueue = DispatchQueue(label: "com.taunais.iscsikit.stop")
    private var trace: TraceLog!
    // Set once in run(), before anything else is started.
    private var driver: TargetDriver!
    private var source = Source.list([])
    private var traceTasks = false
    private var writesSupported = false
    private var control: Control.Server?

    /// A configured target, connected or not.
    private struct Link {
        var entry: DaemonConfig.TargetEntry
        var allowWrites: Bool
        var state = Control.State.disconnected
        var problem: String?
        /// Kept connected: tried again after a failure.
        var active = false
        /// Disconnected only to connect again.
        var reviving = false
        var failures = 0
        var nextTry: UInt64 = 0
        var slot: UInt64?
        /// The volume being mounted or unmounted.
        var changing: UInt64?
        var volumeProblem: String?
    }

    // Everything here is under `lock`, never held while waiting for anything.
    private let lock = NSLock()
    private var sessions: [UInt64: Session] = [:]
    private var links: [String: Link] = [:]
    private var connections = Connections()
    private var blockedSlots: Set<UInt64> = []  // with a disk nobody could remove
    private var operations = 0                  // connecting or disconnecting now
    private var stopping = false
    private var stopProblem: String?
    /// What macOS says of each volume. Asked again after a few seconds: it may
    /// know one later than its disk, and a locked one changes nothing else.
    private var described: [UInt64: (media: [VolumeShutdown.Media], volumes: [Control.Volume], at: TimeInterval)] = [:]

    /// Connecting and disconnecting block for a while: each on its own thread.
    private let workQueue = DispatchQueue(label: "com.taunais.iscsikit.work", attributes: .concurrent)
    private let filesQueue = DispatchQueue(label: "com.taunais.iscsikit.files")
    private let outageQueue = DispatchQueue(label: "com.taunais.iscsikit.outage")

    private var timers: [DispatchSourceTimer] = []
    private var dextEventIndex: UInt64 = 0  // traceQueue
    private var dextEventsLost: UInt64 = 0  // traceQueue
    private var reported = ISCSIKitStats()  // statsQueue
    private var recoveredTasks = 0          // dextQueue
    private var acceptingTasks = true       // dextQueue
    private var powerNotifier: io_object_t = 0
    private var powerRootPort: io_connect_t = 0

    /// The tests use others.
    struct Disks {
        var snapshot: (_ targets: Set<UInt64>) throws -> [VolumeShutdown.Media] = MountedDisk.snapshot
        var prepare: (_ targets: Set<UInt64>, _ unreachable: (Set<UInt64>) -> String?) -> String? = MountedDisk.prepare
        var volumes: (_ media: [VolumeShutdown.Media]) -> [Control.Volume] = MountedDisk.volumes
        var change: (_ volume: VolumeShutdown.Media, _ mount: Bool) -> String? = MountedDisk.change
    }
    /// Milliseconds: an outage that macOS may not survive, and the time that the
    /// volumes have to come back by themselves.
    struct Limits { var longOutage: UInt64 = 60_000, settle: UInt64 = 15_000 }
    private let limits: Limits
    private let makeDriver: (DispatchQueue) throws -> TargetDriver
    private let disks: Disks
    private let exit: (Int32) -> Void

    init(makeDriver: @escaping (DispatchQueue) throws -> TargetDriver = { try DextClient(queue: $0) },
         disks: Disks = Disks(), limits: Limits = Limits(), exit: @escaping (Int32) -> Void = { _exit($0) }) {
        self.makeDriver = makeDriver
        self.limits = limits
        self.disks = disks
        self.exit = exit
    }

    static func milliseconds() -> UInt64 { TraceLog.now() / 1_000_000 }
    static func microseconds() -> UInt64 { TraceLog.now() / 1_000 }

    enum Source {
        /// A list the app edits, read again at each connection. The daemon keeps
        /// its own files beside it.
        case file(URL)
        case list([DaemonConfig.TargetEntry])

        var file: URL? {
            guard case .file(let path) = self else { return nil }
            return path
        }
    }

    /// Serves until a signal arrives or the app asks to stop. `idle`: connects
    /// nothing by itself, except the disks an earlier daemon left behind.
    func run(_ source: Source, idle: Bool = false) throws -> Never {
        try start(source, idle: idle) {
            installSignalHandlers()
            registerForPowerNotifications()
        }
        dispatchMain()
    }

    /// `ready`: the driver is ours, and nothing is connected yet.
    func start(_ source: Source, idle: Bool = false, ready: () -> Void = {}) throws {
        // libiscsi writes to the socket without asking for no signal: a reset
        // connection would kill the daemon, and with it every other disk.
        signal(SIGPIPE, SIG_IGN)
        self.source = source
        // No setting overrides this: the payload would reach the LUN as zeros.
        writesSupported = ReadOnlyPolicy.writesSupported()
        traceTasks = try readList().trace
        trace = TraceLog(full: traceTasks)

        // The driver first: it accepts one daemon at a time, and logging in
        // would take the sessions away from the one already running.
        driver = try makeDriver(dextQueue)
        let order = try refreshLinks()
        if let file = source.file {
            do { connections = try Connections.load(from: Connections.path(besides: file)) } catch {
                logError("the record of connections cannot be read, starting a new one: \(error)")
            }
        }
        for key in order.prefix(Int(ISCSIKIT_MAX_TARGETS)) where connections.targets[key] == nil {
            _ = connections.slot(for: key, of: UInt64(ISCSIKIT_MAX_TARGETS), unavailable: [])
        }
        try takeOverDisks()
        saveConnections()

        say("task trace: \(trace.path)")
        // What the driver's ring still has of earlier daemons goes before the
        // mark, so that any loss after it is a loss of this run.
        _ = traceQueue.sync { drainTrace() }
        trace.note("daemon started")
        driver.onTaskPending = { [weak self] taskID, seq in
            self?.trace.routine("Callback", seq: seq, task: taskID)
            self?.takeTask(taskID, seq: seq)
        }
        try driver.registerCallback()
        // Safety net for lost notifications.
        every(1000, on: dextQueue) { [weak self] in self?.sweepPending() }
        // The dext's ring holds ISCSIKIT_EVENT_RING events, about 6 per task.
        every(100, on: traceQueue) { [weak self] in _ = self?.drainTrace() }
        every(250, on: traceFileQueue) { [weak self] in self?.trace.flush() }
        every(5000, on: statsQueue) { [weak self] in self?.reportStats() }
        ready()

        if let file = source.file {
            do {
                control = try Control.Server(at: Control.path(besides: file)) { [weak self] in
                    self?.handle($0) ?? Control.Reply(error: "stopping")
                }
            } catch {
                logError("the app cannot control this daemon: \(error)")
            }
        }
        if !idle {
            // Disks of an earlier daemon go on whatever this says: see takeOverDisks.
            for key in order where lock.withLock({ links[key]?.entry.connectsAtLogin ?? connections.wants(key) }) {
                connect(key)
            }
        }
        every(1000, on: workQueue) { [weak self] in self?.retryFailed() }
        every(1000, on: outageQueue) { [weak self] in self?.bringBackVolumes() }
    }

    private func every(_ ms: Int, on queue: DispatchQueue, _ body: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms))
        timer.setEventHandler(handler: body)
        timer.resume()
        timers.append(timer)
    }

    private func waitUntil(seconds: Double, _ condition: () throws -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if (try? condition()) == true { return true }
            let left = end - ProcessInfo.processInfo.systemUptime
            if left <= 0 { break }
            usleep(UInt32(min(0.1, left) * 1_000_000))
        } while ProcessInfo.processInfo.systemUptime < end
        return false
    }

    /// Finds out which disk this is with a login that changes nothing there:
    /// the one made to write resets the LUN.
    private func identify(_ session: Session) throws {
        var problem: Error?
        for (index, url) in session.urls.enumerated() {
            do {
                try identify(session, by: url)
                return session.paths.prefer(index)
            } catch {
                if session.urls.count > 1 { logError("target \(session.targetID), path \(index + 1): \(error)") }
                problem = problem ?? error
            }
        }
        if let problem { throw problem }
    }

    private func identify(_ session: Session, by url: Initiator.TargetURL) throws {
        let probe = LibiscsiTransport(url: url, queue: session.queue, endEarlierCommands: false) { initiator in
            let capacity = try initiator.readCapacity(lun: session.url.lun)
            session.identity = try initiator.identity(of: session.url, capacity: capacity)
            session.size = capacity.bytes
            let device = try initiator.inquiry(lun: session.url.lun)
            let gib = String(format: "%.1f", Double(capacity.bytes) / 1_073_741_824)
            say("target \(session.targetID): \(device), \(url.description), \(gib) GiB")
        }
        defer { probe.close() }
        try probe.login()
    }

    /// Makes the worker of a session whose identity is known. Its first login is
    /// still to come.
    private func prepare(_ session: Session) {
        let targetID = session.targetID
        let allowWrites = session.allowWrites, identity = session.identity, urls = session.urls, queue = session.queue
        let path: (Int, Int, Bool) -> LibiscsiTransport = { index, number, endEarlierCommands in
            LibiscsiTransport(url: urls[index], session: number, queue: queue,
                              endEarlierCommands: allowWrites && endEarlierCommands) { initiator in
                let capacity = try initiator.readCapacity(lun: urls[index].lun)
                // The kernel still believes in the first one.
                guard try initiator.identity(of: urls[index], capacity: capacity) == identity else {
                    throw ISCSIError.libiscsi("this is not the same LUN, or its size changed; "
                                              + "disconnect it and connect it again")
                }
            }
        }
        session.worker = SessionWorker(
            makeTransport: { [weak self, unowned session] in
                guard urls.count > 1 else { return path(0, 0, true) }
                return MultipathTransport(
                    paths: session.paths, queue: queue, now: Self.milliseconds,
                    log: { [weak self] text in
                        logError("target \(targetID): \(text)")
                        self?.trace.note("target \(targetID): \(text)")
                    },
                    onPaths: { [weak self, weak session] working in self?.lock.withLock { session?.working = working } },
                    make: path)
            },
            runLater: { session.queue.async(execute: $0) },
            now: Self.milliseconds,
            log: { [weak self] text in
                logError("target \(targetID): \(text)")
                self?.trace.note("target \(targetID): \(text)")
            },
            onChange: { [weak self, weak session] online in
                guard let self, let session else { return }
                self.lock.withLock {
                    session.online = online
                    if !online { session.activity.reconnections += 1 }
                }
            },
            report: { [weak self, weak session] command, outcome in
                guard let self else { return }
                if let session { self.count(command, outcome, in: session) }
                self.report(command, outcome)
            })
        let timer = DispatchSource.makeTimerSource(queue: session.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak session] in session?.worker.tick() }
        timer.resume()
        session.timer = timer
    }

    private func count(_ command: SCSICommand, _ outcome: CommandOutcome, in session: Session) {
        let waited = Self.microseconds() - command.arrived
        lock.withLock {
            guard case .answered(let result) = outcome else { return session.activity.failures += 1 }
            switch command.direction {
            case .read:
                session.activity.read.commands += 1
                session.activity.read.bytes += UInt64(result.dataIn.count)
                session.activity.read.waited += waited
            case .write:
                session.activity.write.commands += 1
                session.activity.write.bytes += Self.written(command, result)
                session.activity.write.waited += waited
            case .none: break
            }
        }
    }

    /// Only what the target accepted: nothing unless GOOD.
    private static func written(_ command: SCSICommand, _ result: Initiator.RawResult) -> UInt64 {
        result.status == 0 ? UInt64(max(0, Int(command.transferLength) - result.residual)) : 0
    }

    // MARK: - The target list

    private func readList() throws -> (entries: [DaemonConfig.TargetEntry], allowWrites: Bool, trace: Bool) {
        switch source {
        case .list(let entries): return (entries, false, false)
        case .file(let path):
            let config = try DaemonConfig.load(from: path)
            return (config.targets, config.allowWrites ?? false, config.traceTasks ?? false)
        }
    }

    /// Brings the links up to date with the list and returns their keys in order.
    /// A target in use keeps what it was connected with.
    @discardableResult private func refreshLinks() throws -> [String] {
        let list = try readList()
        let parser = try Initiator()
        var order: [String] = []
        var found: [String: DaemonConfig.TargetEntry] = [:]
        for entry in list.entries {
            guard let url = try? parser.parseURL(entry.url) else {
                logError("a target is ignored: its address is not valid")
                continue
            }
            let key = KnownDisks.key(target: url.target, lun: url.lun)
            guard found[key] == nil else {
                logError("\(key) is listed twice: only the first entry counts")
                continue
            }
            found[key] = entry
            order.append(key)
        }
        lock.withLock {
            for (key, link) in links where found[key] == nil && [.disconnected, .failed].contains(link.state) {
                links[key] = nil
            }
            for (key, entry) in found {
                let writes = entry.allowWrites ?? list.allowWrites
                if links[key] == nil {
                    links[key] = Link(entry: entry, allowWrites: writes)
                } else if [.disconnected, .failed].contains(links[key]!.state) {
                    links[key]!.entry = entry
                    links[key]!.allowWrites = writes
                }
            }
        }
        return order
    }

    private func slotsInUse() -> [UInt64] { lock.withLock { sessions.keys.sorted() } }

    private func saveConnections() {
        guard let file = source.file else { return }
        // On one queue, each writes the latest: the last one is never older.
        filesQueue.sync {
            do { try lock.withLock { connections }.save(to: Connections.path(besides: file)) } catch {
                logError("the record of connections could not be saved: \(error)")
            }
        }
    }

    // MARK: - Requests from the app

    private func handle(_ request: Control.Request) -> Control.Reply {
        var error: String?
        if request.command != .status { lock.withLock { stopProblem = nil } }
        switch request.command {
        case .status: break
        case .stop: stopQueue.async { [self] in shutDown() }
        case .mount, .unmount:
            if let key = request.target, let volume = request.volume {
                change(volume, of: key, mount: request.command == .mount)
            } else {
                error = "unknown request"
            }
        case .connect, .disconnect:
            do {
                let order = try request.command == .connect ? refreshLinks() : lock.withLock { links.keys.sorted() }
                let keys = request.target.map { [$0] } ?? order
                for key in keys {
                    guard lock.withLock({ links[key] != nil }) else {
                        error = "that target is not in the list"
                        continue
                    }
                    request.command == .connect ? connect(key) : disconnect(key)
                }
            } catch let failure {
                error = "the target list cannot be read: \(failure)"
            }
        }
        return status(error: error)
    }

    private func status(error: String?) -> Control.Reply {
        let media = (try? disks.snapshot(Set(slotsInUse()))) ?? []
        let volumes = describe(media)
        return lock.withLock {
            let targets = links.keys.sorted().map { key -> Control.Target in
                let link = links[key]!
                var target = Control.Target(key: key, state: link.state, problem: link.problem)
                guard let slot = link.slot, let session = sessions[slot] else { return target }
                if link.state == .connected, !session.online { target.state = .reconnecting }
                target.writable = session.allowWrites
                let mine = media.filter { $0.target == slot }
                target.disk = mine.first?.disk
                target.volumes = mine.compactMap(\.mountPoint)
                target.allVolumes = volumes[slot] ?? []
                target.changingVolume = link.changing
                target.volumeProblem = link.volumeProblem
                target.activity = session.activity
                target.activity?.time = Self.microseconds()
                if session.urls.count > 1 { target.paths = session.urls.indices.map(session.working.contains) }
                return target
            }
            return Control.Reply(targets: targets, error: error ?? stopProblem)
        }
    }

    // MARK: - Volumes

    private func describe(_ media: [VolumeShutdown.Media]) -> [UInt64: [Control.Volume]] {
        let space = media.contains { $0.mountPoint != nil } ? MountedDisk.space() : [:]
        let old = lock.withLock { described }
        let now = ProcessInfo.processInfo.systemUptime
        var new = old.filter { _ in false }
        for (slot, mine) in Dictionary(grouping: media, by: \.target) {
            if let known = old[slot], known.media == mine, now - known.at < 5 {
                new[slot] = known
            } else {
                new[slot] = (mine, disks.volumes(mine), now)
            }
        }
        lock.withLock { described = new }
        return new.mapValues { entry in
            entry.volumes.map { volume in
                guard let bytes = volume.mountPoint.flatMap({ space[$0] }) else { return volume }
                var volume = volume
                (volume.size, volume.free) = (bytes.size, bytes.free)
                return volume
            }
        }
    }

    /// The disk stays connected, and its other volumes as they are.
    private func change(_ volume: UInt64, of key: String, mount: Bool) {
        let slot: UInt64? = lock.withLock {
            guard !stopping, let link = links[key], link.state == .connected, link.changing == nil,
                  let slot = link.slot, sessions[slot] != nil else { return nil }
            operations += 1
            links[key]!.changing = volume
            links[key]!.volumeProblem = nil
            return slot
        }
        guard let slot else { return }
        workQueue.async { [self] in
            let problem = change(volume, in: slot, mount: mount)
            if let problem { logError("\(key): a volume was not \(mount ? "mounted" : "unmounted"): \(problem)") }
            lock.withLock {
                links[key]?.changing = nil
                links[key]?.volumeProblem = problem
                described[slot] = nil
                operations -= 1
            }
        }
    }

    private func change(_ volume: UInt64, in slot: UInt64, mount: Bool) -> String? {
        // macOS would finish it when the target comes back, long after.
        if let reason = silentTarget([slot]) { return Self.plain(reason) }
        // By its identity: the name disk4s1 may be another disk's by now.
        guard let media = try? disks.snapshot([slot]), let found = media.first(where: { $0.id == volume }) else {
            return "That volume is no longer there."
        }
        guard (found.mountPoint == nil) == mount else { return nil }
        guard let reason = disks.change(found, mount) else { return nil }
        logError(reason)
        return mount ? "macOS could not mount the volume. If it is encrypted, unlock it in Disk Utility."
            : "A file or program is using the volume. Close it and try again."
    }

    // MARK: - Connecting and disconnecting one target

    /// Starts `body` on its own thread if the target is in one of `states`.
    private func begin(_ key: String, from states: Set<Control.State>, to state: Control.State,
                       _ body: @escaping @Sendable (Link) -> Void) {
        let link: Link? = lock.withLock {
            guard !stopping, let link = links[key], states.contains(link.state) else { return nil }
            operations += 1
            links[key]!.state = state
            links[key]!.problem = nil
            return links[key]
        }
        guard let link else { return }
        workQueue.async { [self] in
            body(link)
            lock.withLock { operations -= 1 }
        }
    }

    private func connect(_ key: String) {
        lock.withLock {
            links[key]?.active = true
            links[key]?.failures = 0
            connections.targets[key]?.wanted = true
        }
        open(key)
    }

    private func open(_ key: String) {
        begin(key, from: [.disconnected, .failed], to: .connecting) { [self] link in
            do {
                let slot = try reserveSlot(key)
                saveConnections()
                let session = Session(targetID: slot, urls: try link.entry.resolveAll(try Initiator()),
                                      allowWrites: writesSupported && link.allowWrites)
                if link.allowWrites, !writesSupported {
                    say("WARNING: allowWrites is ignored: writing needs macOS 27.3 or later. Targets are read only")
                }
                try session.queue.sync { try identify(session) }
                try checkKnownDisk(session, key)
                for other in lock.withLock({ blockedSlots }) where try driver.claimTarget(other, identity: session.identity) {
                    throw ISCSIError.libiscsi("Its disk is still in use from an earlier connection. Eject it and try again.")
                }
                try claim(slot, identity: session.identity)
                try serve(session, key)
                say("target \(slot) registered: its LUN should appear as a disk")
            } catch {
                logError("\(key): \(error)")
                lock.withLock {
                    guard var link = links[key] else { return }
                    link.state = .failed
                    link.problem = "\(error)"
                    link.failures += 1
                    link.nextTry = Self.milliseconds() + min(300_000, 5000 << UInt64(min(link.failures, 6)))
                    links[key] = link
                }
            }
        }
    }

    private func reserveSlot(_ key: String) throws -> UInt64 {
        try lock.withLock {
            let others = links.filter { $0.key != key && ![.disconnected, .failed].contains($0.value.state) }
            let used = blockedSlots.union(others.values.compactMap(\.slot)).union(sessions.keys)
            guard let slot = connections.slot(for: key, of: UInt64(ISCSIKIT_MAX_TARGETS), unavailable: used) else {
                throw ISCSIError.libiscsi("No more targets can be connected at once.")
            }
            links[key]?.slot = slot
            return slot
        }
    }

    /// First login and disk. On failure nothing is left behind.
    private func serve(_ session: Session, _ key: String) throws {
        let slot = session.targetID
        warnIfWritable(session)
        do {
            try session.queue.sync {
                prepare(session)
                try session.worker.start()
            }
            lock.withLock { sessions[slot] = session }
            try driver.registerTarget(slot)
            lock.withLock { links[key]?.state = .connected }
        } catch {
            session.queue.sync {
                session.timer?.cancel()
                session.worker.stop()
            }
            lock.withLock { sessions[slot] = nil }
            // One left by an earlier daemon stays, for the next attempt.
            if let media = try? disks.snapshot([slot]), media.isEmpty {
                try? driver.unregisterTarget(slot)
            }
            throw error
        }
    }

    private func warnIfWritable(_ session: Session) {
        guard session.allowWrites else { return }
        say("WARNING: target \(session.targetID) is writable: medium-modifying commands will reach it")
    }

    private func disconnect(_ key: String) {
        let idle = lock.withLock { () -> Bool in
            guard let link = links[key] else { return false }
            if link.reviving {
                links[key]!.active = false
                connections.targets[key]?.wanted = false
                return true
            }
            guard [.failed, .disconnected].contains(link.state) else { return false }
            links[key]!.active = false
            links[key]!.state = .disconnected
            links[key]!.problem = nil
            connections.targets[key]?.wanted = false
            return true
        }
        if idle { return saveConnections() }
        begin(key, from: [.connected], to: .disconnecting) { [self] link in
            let problem = close(link)
            lock.withLock {
                links[key]?.problem = problem
                links[key]?.state = problem == nil ? .disconnected : .connected
                guard problem == nil else { return }
                links[key]?.active = false
                connections.targets[key]?.wanted = false
            }
            if let problem { logError("\(key): not disconnected: \(problem)") } else {
                saveConnections()
                say("\(key): disconnected")
            }
        }
    }

    /// Nil once the disk is gone. The other targets go on meanwhile.
    private func close(_ link: Link) -> String? {
        guard let slot = link.slot, let session = lock.withLock({ sessions[slot] }) else { return nil }
        // No new one starts: the target is not connected any more.
        guard waitUntil(seconds: 90, { self.lock.withLock { !self.links.values.contains { $0.slot == slot && $0.changing != nil } } }) else {
            return "macOS is still working with the disk. Try again."
        }
        if let reason = disks.prepare([slot], silentTarget) { return Self.plain(reason) }
        // With the volumes unmounted only the kernel's polling is left. A login
        // in progress ends by its own time limits.
        guard BoundedClose.run([Self.closing(session)], within: 60) else {
            return "The connection did not close in time. Try again."
        }
        do { try driver.unregisterTarget(slot) } catch { return "\(error)" }
        // Longer than the driver itself waits for the target's tasks (30 s).
        guard waitUntil(seconds: 35, { try self.driver.claimTarget(slot, identity: 0) }) else {
            return "macOS did not let go of the disk. Try again, or restart the Mac."
        }
        lock.withLock { sessions[slot] = nil }
        return nil
    }

    /// diskutil and the registry name partitions; the app shows this instead.
    private static func plain(_ reason: String) -> String {
        guard !reason.hasPrefix("cannot verify mounted volumes") else {
            logError(reason)
            return "macOS is still working with the disk. Try again."
        }
        guard reason.contains("could not be unmounted") || reason.contains("is in use")
                || reason.contains("still in use") else { return reason }
        logError(reason)
        return "A file or program is using the disk. Close it and try again."
    }

    /// After a long outage macOS may have given up on a disk that works again: it
    /// is there, and its volumes are not. Connecting it again brings them back.
    /// Without an outage, whoever unmounted them meant to.
    private func bringBackVolumes() {
        let now = Self.milliseconds()
        let live = lock.withLock { () -> [(key: String, slot: UInt64, session: Session)] in
            links.compactMap { key, link in
                guard link.state == .connected, let slot = link.slot, let session = sessions[slot] else { return nil }
                return (key, slot, session)
            }
        }
        for (key, slot, session) in live {
            let (online, outage) = lock.withLock { (session.online, session.outage) }
            guard var next = outage else {
                guard !online else { continue }
                let had = hasVolumes(slot)
                lock.withLock { session.outage = .init(start: now, hadVolumes: had) }
                continue
            }
            if next.hadVolumes == nil { next.hadVolumes = hasVolumes(slot) }
            if !online { next.end = nil } else if next.end == nil { next.end = now }
            guard let end = next.end, now >= end + limits.settle else {
                lock.withLock { session.outage = next }
                continue
            }
            let isLost = next.hadVolumes == true && end - next.start >= limits.longOutage
            // Without an answer it is asked again.
            guard let has = isLost ? hasVolumes(slot) : true else { continue }
            // If it cannot be disconnected, later.
            next.end = now + 3 * limits.settle
            lock.withLock { session.outage = has ? nil : next }
            if has { continue }
            say("\(key): macOS gave up on the disk during the outage; connecting it again")
            begin(key, from: [.connected], to: .disconnecting) { [self] link in
                lock.withLock { links[key]?.reviving = true }
                let problem = close(link)
                lock.withLock {
                    links[key]?.reviving = false
                    links[key]?.problem = problem
                    // The user may have asked meanwhile to disconnect it.
                    let isWanted = links[key]?.active == true
                    links[key]?.state = problem != nil ? .connected : isWanted ? .failed : .disconnected
                    links[key]?.nextTry = 0
                }
                if let problem { logError("\(key): not connected again: \(problem)") }
            }
        }
    }

    /// Nil if macOS does not say.
    private func hasVolumes(_ slot: UInt64) -> Bool? {
        (try? disks.snapshot([slot]))?.contains { $0.mountPoint != nil }
    }

    private func retryFailed() {
        let now = Self.milliseconds()
        let due = lock.withLock {
            links.filter { $0.value.active && $0.value.state == .failed && $0.value.nextTry <= now }.map(\.key)
        }
        guard !due.isEmpty else { return }
        // The list may have been corrected, or the target removed from it.
        do { try refreshLinks() } catch { return logError("the target list cannot be read: \(error)") }
        for key in due { open(key) }
    }

    // MARK: - Disks of an earlier daemon

    /// Disks outlive the daemon. Runs before any task is served. The ones whose
    /// LUN is known go on under the same slot, and their I/O waits for the login;
    /// others are removed: their I/O must never reach another disk.
    private func takeOverDisks() throws {
        var known = KnownDisks()
        if let file = source.file { known = try KnownDisks.load(from: KnownDisks.path(besides: file)) }
        for slot in 0..<UInt64(ISCSIKIT_MAX_TARGETS) where try !driver.claimTarget(slot, identity: 0) {
            // The driver says which LUN it was; the record of slots could be lost.
            let owner = try known.disks.first {
                try links[$0.key] != nil && driver.claimTarget(slot, identity: $0.value.replacement ?? $0.value.identity)
            }
            do {
                if let (key, disk) = owner {
                    connections.move(key, to: slot)
                    try resume(key, slot: slot, disk)
                } else {
                    try removeDisk(slot)
                }
            } catch {
                logError("target \(slot): the disk of an earlier daemon stays: \(error)")
                if owner == nil { blockedSlots.insert(slot) }  // otherwise `open` takes it over
            }
        }
    }

    private func resume(_ key: String, slot: UInt64, _ disk: KnownDisks.Disk) throws {
        let link = links[key]!
        let session = Session(targetID: slot, urls: try link.entry.resolveAll(try Initiator()),
                              allowWrites: writesSupported && link.allowWrites && disk.replacement == nil)
        session.identity = disk.replacement ?? disk.identity
        warnIfWritable(session)
        lock.withLock {
            sessions[slot] = session
            links[key]!.slot = slot
            links[key]!.active = true
            links[key]!.state = .connected
        }
        session.queue.async { [self] in
            prepare(session)
            do { try session.worker.start() } catch { logError("target \(slot): \(error); trying again") }
        }
        try driver.registerTarget(slot)
        say("target \(slot) registered again: \(session.url.description)")
    }

    private func removeDisk(_ slot: UInt64) throws {
        let media = try disks.snapshot([slot])
        guard !media.contains(where: { $0.mountPoint != nil || $0.openLeaf }) else {
            throw ISCSIError.libiscsi("it is in use")
        }
        say("target \(slot): removing the disk of an earlier configuration")
        try driver.unregisterTarget(slot)
        guard waitUntil(seconds: 15, { try self.driver.claimTarget(slot, identity: 0) }) else {
            throw ISCSIError.libiscsi("macOS did not let go of it")
        }
    }

    private func claim(_ slot: UInt64, identity: UInt64) throws {
        if try driver.claimTarget(slot, identity: identity) { return }
        try removeDisk(slot)
        guard try driver.claimTarget(slot, identity: identity) else {
            throw ISCSIError.libiscsi("target \(slot) is still in use by another LUN")
        }
    }

    /// A LUN that is not the one we knew at that address is served read only.
    private func checkKnownDisk(_ session: Session, _ key: String) throws {
        guard let file = source.file else { return }
        let path = KnownDisks.path(besides: file)
        let recognized = try filesQueue.sync {
            let before = try KnownDisks.load(from: path)
            var known = before
            let recognized = known.recognize(session.identity, size: session.size, at: key)
            if known != before { try known.save(to: path) }
            return recognized
        }
        guard !recognized else { return }
        session.allowWrites = false
        logError("target \(session.targetID): not the disk seen here before, or its size changed; "
                 + "read only until you confirm it in the app")
    }

    // MARK: - From the dext (dextQueue)

    private func takeTask(_ taskID: UInt64, seq: UInt64) {
        guard acceptingTasks else {
            // Still pending in the driver. Only its target drain can end it.
            trace.routine("StopPending", seq: seq, task: taskID)
            return
        }
        let descriptor: ISCSIKitTaskDescriptor, received: Data?
        do {
            (descriptor, received) = try driver.dequeueTask(taskID, seq: seq)
        } catch {
            // Nothing to complete: the dext closes the task itself.
            trace.daemon("DequeueFailed", seq: seq, task: taskID, "error=\"\(error)\"")
            if CompletionError(code: error.dextCode) == .detached { dextGone(error) }
            return
        }
        trace.routine("DequeueOK", seq: seq, task: taskID,
                     "len=\(descriptor.transferLength) dir=\(descriptor.direction)")
        let direction: Initiator.TransferDirection
        switch UInt32(descriptor.direction) {
        case kISCSIKitWrite.rawValue: direction = .write
        case kISCSIKitRead.rawValue: direction = .read
        default: direction = .none
        }
        let cdb = withUnsafeBytes(of: descriptor.cdb) { Data($0.prefix(Int(descriptor.cdbLength))) }
        let command = SCSICommand(
            seq: seq, taskID: taskID, targetID: descriptor.targetID,
            clientEpoch: descriptor.clientEpoch, cdb: cdb, direction: direction,
            transferLength: descriptor.transferLength, payload: received ?? Data(),
            deadline: descriptor.deadlineNs / 1_000_000, arrived: Self.microseconds())
        if traceTasks {
            trace.daemon("Command", seq: seq, task: taskID, "cdb=\"\(CDB.describe(cdb))\"")
        }
        guard received != nil else {
            report(command, .transportFailure("the data to write did not arrive"))
            return
        }
        guard let session = lock.withLock({ sessions[descriptor.targetID] }) else {
            report(command, .transportFailure("no such target"))
            return
        }
        if let answer = VirtualLUN.answer(lun: descriptor.lun, cdb: cdb,
                                          transferLength: descriptor.transferLength) {
            report(command, .answered(answer))
            return
        }
        // Default deny: nothing off the allowlist gets near the transport.
        if !session.allowWrites, !ReadOnlyPolicy.isAllowed(cdb: cdb) {
            trace.daemon("Rejected", seq: seq, task: taskID, "cdb=\"\(CDB.describe(cdb))\"")
            report(command, .answered(Initiator.RawResult(
                status: 0x02, dataIn: Data(), sense: Data(ReadOnlyPolicy.writeProtectedSense()),
                residual: 0)))
            return
        }
        session.queue.async { session.worker.submit(command) }
    }

    /// Takes tasks that have waited over 2 s: their notification was lost.
    /// Harmless if it was only late, since a task can be dequeued once.
    private func sweepPending() {
        guard acceptingTasks else { return }
        let waiting: [(taskID: UInt64, ageMs: UInt64, seq: UInt64)]
        do {
            waiting = try driver.listPending(minAgeMs: 2000)
        } catch {
            if CompletionError(code: error.dextCode) == .detached { dextGone(error) }
            return
        }
        for entry in waiting {
            recoveredTasks += 1
            logError("STUCK task \(entry.taskID) seq \(entry.seq) after \(entry.ageMs) ms "
                     + "(\(recoveredTasks) recovered so far)")
            trace.daemon("STUCK", seq: entry.seq, task: entry.taskID, "ageMs=\(entry.ageMs)")
            takeTask(entry.taskID, seq: entry.seq)
        }
    }

    // MARK: - To the dext (session queue, or dextQueue for refusals)

    private func report(_ command: SCSICommand, _ outcome: CommandOutcome) {
        var response = ISCSIKitTaskResponse()
        response.taskID = command.taskID
        response.targetID = command.targetID
        response.seq = command.seq
        response.clientEpoch = command.clientEpoch
        var dataIn = Data()
        switch outcome {
        case .answered(let result):
            trace.routine("Response", seq: command.seq, task: command.taskID,
                         "status=0x\(String(result.status, radix: 16)) residual=\(result.residual) "
                         + "dataIn=\(result.dataIn.count)"
                         + (result.sense.isEmpty ? "" : " sense=\(result.sense.map { String(format: "%02x", $0) }.joined())"))
            response.status = result.status
            dataIn = result.dataIn
            if [0x1A, 0x5A].contains(command.cdb.first), result.status == 0,
               lock.withLock({ sessions[command.targetID]?.allowWrites == false }) {
                dataIn = ReadOnlyPolicy.markingProtected(dataIn, to: command.cdb)
            }
            response.bytesTransferred = command.direction == .write
                ? Self.written(command, result) : UInt64(dataIn.count)
            withUnsafeMutableBytes(of: &response.sense) { buffer in
                response.senseLength = UInt8(result.sense.copyBytes(to: buffer))
            }
        case .transportFailure(let reason):
            trace.daemon("TransportError", seq: command.seq, task: command.taskID,
                         "cdb=\"\(CDB.describe(command.cdb))\" error=\"\(reason)\"")
            response.outcome = UInt8(kISCSIKitOutcomeTransport.rawValue)
        case .timedOut(let sent):
            trace.daemon("TransportError", seq: command.seq, task: command.taskID,
                         "cdb=\"\(CDB.describe(command.cdb))\" error=\"timed out, \(sent ? "sent: result unknown" : "never sent")\"")
            response.outcome = UInt8(kISCSIKitOutcomeTimeout.rawValue)
        }
        do {
            try complete(response, dataIn)
        } catch {
            switch CompletionError(code: error.dextCode) {
            case .stale: break  // already closed by the dext
            case .detached: dextGone(error)
            case .failTask:
                response.outcome = UInt8(kISCSIKitOutcomeTransport.rawValue)
                response.senseLength = 0
                response.bytesTransferred = 0
                // If this fails too, the dext's own deadline closes the task.
                try? complete(response, Data())
            }
        }
    }

    private func complete(_ response: ISCSIKitTaskResponse, _ dataIn: Data) throws {
        do {
            try driver.completeTask(response, dataIn: dataIn)
            trace.routine("CompleteRC", seq: response.seq, task: response.taskID,
                         "rc=0x0 status=0x\(String(response.status, radix: 16)) bytes=\(response.bytesTransferred)")
        } catch {
            trace.daemon("CompleteRC", seq: response.seq, task: response.taskID,
                         "rc=0x\(String(error.dextCode, radix: 16))")
            logError("task \(response.taskID) seq \(response.seq): \(error)")
            throw error
        }
    }

    // MARK: - Trace (traceQueue)

    /// False: the driver's events could not all be read.
    private func drainTrace() -> Bool {
        while true {
            do {
                let batch = try driver.readEvents(from: dextEventIndex)
                if batch.lost > 0 {
                    dextEventsLost += batch.lost
                    trace.note("dext ring overwrote \(batch.lost) events (total lost \(dextEventsLost))")
                }
                for event in batch.events { trace.dext(event) }
                dextEventIndex = batch.next
                if batch.events.count < Int(ISCSIKIT_EVENT_BATCH) { return true }
            } catch {
                trace.note("ReadEvents failed: \(error)")
                return false
            }
        }
    }

    private func reportStats() {
        guard let now = try? driver.stats() else { return }
        // Quiet only when nothing happened and nothing is waiting.
        guard now.received != reported.received || now.completed != reported.completed
                || now.pending > 0 || now.inFlight > 0 || now.busy > 0
                || now.timerFailures != reported.timerFailures
                || now.stuckTargets != reported.stuckTargets else { return }
        say("tasks: \(now.received - reported.received) new, \(now.completed) completed of \(now.received), "
              + "\(now.pending) pending, \(now.inFlight) in flight, max held \(now.maxPending), "
              + "refused \(now.refused), expired \(now.expired), stale \(now.staleResponses)"
              + (now.busy > 0 ? ", \(now.busy) in a kernel call" : "")
              + (now.timerFailures > 0 ? ", TIMER FAILURES \(now.timerFailures)" : "")
              + (now.stuckTargets > 0 ? ", TARGETS NOT REMOVED \(now.stuckTargets)" : ""))
        reported = now
    }

    // MARK: - Sleep / wake

    private func registerForPowerNotifications() {
        var notifyPort: IONotificationPortRef?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let pump = Unmanaged<SessionPump>.fromOpaque(refcon).takeUnretainedValue()
            pump.handlePowerMessage(messageType, argument: messageArgument)
        }
        powerRootPort = IORegisterForSystemPower(refcon, &notifyPort, callback, &powerNotifier)
        guard powerRootPort != 0, let notifyPort else {
            logError("power notifications unavailable")
            return
        }
        IONotificationPortSetDispatchQueue(notifyPort, dextQueue)
    }

    private func handlePowerMessage(_ messageType: natural_t, argument: UnsafeMutableRawPointer?) {
        switch messageType {
        case kMessageCanSystemSleep, kMessageSystemWillSleep:
            // Never veto sleep; acknowledge immediately or the system stalls.
            IOAllowPowerChange(powerRootPort, Int(bitPattern: argument))
        case kMessageSystemHasPoweredOn:
            let current = lock.withLock {
                for key in links.keys { links[key]?.nextTry = 0 }
                return Array(sessions.values)
            }
            for session in current {
                session.queue.async { session.worker.reset("system woke") }
            }
        default:
            break
        }
    }

    // MARK: - Shutdown

    private func installSignalHandlers() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: stopQueue)
            source.setEventHandler { [self] in shutDown() }
            source.resume()
            // Keep the source alive for the process lifetime.
            _ = Unmanaged.passRetained(source)
        }
    }

    /// Removing a target cuts off its I/O. If a volume cannot be unmounted,
    /// keep serving all targets, try to restore the previous mounts and let
    /// the next signal retry the shutdown.
    private func shutDown() {
        let refused = lock.withLock {
            if stopping { return true }
            stopping = true
            stopProblem = nil
            return false
        }
        guard !refused else { return }
        say("shutting down")
        // A signal during a connection must not take a partial set of devices.
        let reason = waitUntil(seconds: 40, { self.lock.withLock { self.operations == 0 } })
            ? disks.prepare(Set(slotsInUse()), silentTarget)
            : "A target is still connecting or disconnecting. Try again."
        if let reason {
            logError("not stopping: \(reason)")
            lock.withLock {
                stopping = false
                stopProblem = Self.plain(reason)
            }
            return
        }
        let slots = slotsInUse()
        // The driver ends every outstanding task when removal starts. First
        // finish dequeued commands while it can still accept their replies.
        // If a login or dequeue is stuck, exit for a fresh daemon instead
        // of racing the old worker against removal.
        guard closeSessions() else { return leave(kExitRestart, closed: false) }
        for targetID in slots {
            do { try driver.unregisterTarget(targetID) } catch { logError("target \(targetID): \(error)") }
        }
        // Longer than the driver itself waits for a target's tasks (30 s).
        let end = ProcessInfo.processInfo.systemUptime + 35
        var code: Int32 = 0
        for targetID in slots
        where !waitUntil(seconds: max(0, end - ProcessInfo.processInfo.systemUptime),
                         { try self.driver.claimTarget(targetID, identity: 0) }) {
            logError("target \(targetID) was not removed: its disk needs this daemon, or a restart of the Mac")
            code = kExitRestart
        }
        leave(code, closed: true)
    }

    /// Names a target that gives no sign of life within 10 s.
    private func silentTarget(_ targets: Set<UInt64>) -> String? {
        let end = DispatchTime.now() + 10
        let current = lock.withLock { sessions }
        let asked = targets.sorted().compactMap { id in current[id].map { (id, $0, DispatchSemaphore(value: 0)) } }
        for (_, session, answered) in asked {
            session.queue.async {
                session.worker.askPeer()
                Self.awaitAnswer(session, until: end, answered)
            }
        }
        for (id, _, answered) in asked where answered.wait(timeout: end) == .timedOut {
            logError("target \(id) does not answer")
            return "The target does not answer and has mounted volumes. Try again when it is back."
        }
        return nil
    }

    private static func awaitAnswer(_ session: Session, until end: DispatchTime, _ answered: DispatchSemaphore) {
        if session.worker.peerAnswered() {
            answered.signal()
        } else if DispatchTime.now() < end {
            session.queue.asyncAfter(deadline: .now() + 0.05) { awaitAnswer(session, until: end, answered) }
        }
    }

    /// The dext cut us off or went away. Its tasks are already failed there;
    /// what is left is to drop the sessions, so nothing sent can still land,
    /// and start again.
    private func dextGone(_ error: Error) {
        stopQueue.async { [self] in
            let already = lock.withLock {
                defer { stopping = true }
                return stopping
            }
            guard !already else { return }
            logError("the driver no longer accepts this daemon: \(error); restarting")
            leave(kExitRestart, closed: closeSessions())
        }
    }

    /// Every wait here is bounded: a session can be stuck logging in, and the
    /// driver takes no other daemon until this process is gone. Exiting closes
    /// the sockets and throws away what they had not sent.
    private func closeSessions() -> Bool {
        let admission = BoundedClose.Work(on: dextQueue) { [self] in acceptingTasks = false }
        return BoundedClose.run(lock.withLock { sessions.values.map(Self.closing) }, after: admission, within: 5)
    }

    private static func closing(_ session: Session) -> BoundedClose.Work {
        BoundedClose.Work(on: session.queue) {
            session.timer?.cancel()
            session.worker.stop()
        }
    }

    private func leave(_ code: Int32, closed: Bool) {
        control?.stop()
        if !closed {
            logError("task intake or a session did not close in time")
        }
        let written = DispatchSemaphore(value: 0)
        traceQueue.async { [self] in
            // Only a complete trace gets the mark check-trace.py looks for.
            if drainTrace(), closed { trace.note("daemon stopped") }
            traceFileQueue.async { [self] in
                trace.flush()
                written.signal()
            }
        }
        if written.wait(timeout: .now() + 5) == .timedOut {
            logError("the trace could not be written in time")
        }
        _ = Output.flush(seconds: 2)
        // Not the C exit: it would flush stdio, and could wait for the disk again.
        exit(code)
    }
}
