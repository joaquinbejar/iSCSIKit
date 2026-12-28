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
        let url: Initiator.TargetURL
        let queue: DispatchQueue
        var worker: SessionWorker!  // only on `queue`
        var timer: DispatchSourceTimer?
        var identity: UInt64 = 0  // of the LUN found at the first login
        var allowWrites: Bool     // set before any task is served

        init(targetID: UInt64, url: Initiator.TargetURL, allowWrites: Bool) {
            self.allowWrites = allowWrites
            self.targetID = targetID
            self.url = url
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
    private var dext: DextClient!
    private var sessions: [UInt64: Session] = [:]
    private var traceTasks = false

    private var timers: [DispatchSourceTimer] = []
    private var dextEventIndex: UInt64 = 0  // traceQueue
    private var dextEventsLost: UInt64 = 0  // traceQueue
    private var reported = ISCSIKitStats()  // statsQueue
    private var recoveredTasks = 0          // dextQueue
    private var acceptingTasks = true       // dextQueue
    private var stopping = false            // stopQueue
    private var powerNotifier: io_object_t = 0
    private var powerRootPort: io_connect_t = 0

    static func milliseconds() -> UInt64 { TraceLog.now() / 1_000_000 }

    /// Serves every entry as targets 0..n-1 until a signal arrives.
    func run(entries: [DaemonConfig.TargetEntry], allowWrites: Bool = false,
             traceTasks: Bool = false, knownDisks: URL? = nil) throws -> Never {
        // libiscsi writes to the socket without asking for no signal: a reset
        // connection would kill the daemon, and with it every other disk.
        signal(SIGPIPE, SIG_IGN)
        // No setting overrides this: the payload would reach the LUN as zeros.
        let supported = ReadOnlyPolicy.writesSupported()
        self.traceTasks = traceTasks
        trace = TraceLog(full: traceTasks)
        guard entries.count <= Int(ISCSIKIT_MAX_TARGETS) else {
            throw ISCSIError.libiscsi("at most \(ISCSIKIT_MAX_TARGETS) targets")
        }
        if !supported, entries.contains(where: { $0.allowWrites ?? allowWrites }) {
            say("WARNING: allowWrites is ignored: writing needs macOS 27.3 or later. Targets are read only")
        }

        // The driver first: it accepts one daemon at a time, and logging in
        // would take the sessions away from the one already running.
        dext = try DextClient(queue: dextQueue)
        let parser = try Initiator()
        for (index, entry) in entries.enumerated() {
            sessions[UInt64(index)] = Session(
                targetID: UInt64(index), url: try entry.resolve(parser),
                allowWrites: supported && (entry.allowWrites ?? allowWrites))
        }
        let identities = sessions.values.map(\.url.identity)
        guard Set(identities).count == identities.count else {
            throw ISCSIError.libiscsi("the same LUN is listed twice")
        }
        let ordered = sessions.values.sorted { $0.targetID < $1.targetID }
        for session in ordered {
            try session.queue.sync { try identify(session) }
        }
        if let knownDisks { try checkKnownDisks(ordered, at: knownDisks) }
        for session in ordered {
            if session.allowWrites {
                say("WARNING: target \(session.targetID) is writable: medium-modifying commands will reach it")
            }
            try session.queue.sync { try start(session) }
        }
        try claimTargets()

        say("task trace: \(trace.path)")
        // What the driver's ring still has of earlier daemons goes before the
        // mark, so that any loss after it is a loss of this run.
        _ = traceQueue.sync { drainTrace() }
        trace.note("daemon started")
        dext.onTaskPending = { [weak self] taskID, seq in
            self?.trace.routine("Callback", seq: seq, task: taskID)
            self?.takeTask(taskID, seq: seq)
        }
        try dext.registerCallback()
        // Safety net for lost notifications.
        every(1000, on: dextQueue) { [weak self] in self?.sweepPending() }
        // The dext's ring holds ISCSIKIT_EVENT_RING events, about 6 per task.
        every(100, on: traceQueue) { [weak self] in _ = self?.drainTrace() }
        every(250, on: traceFileQueue) { [weak self] in self?.trace.flush() }
        every(5000, on: statsQueue) { [weak self] in self?.reportStats() }

        // A signal during registration must not let shutdown snapshot a
        // partial set of devices, then race the remaining registrations.
        try stopQueue.sync {
            installSignalHandlers()
            registerForPowerNotifications()
            for targetID in sessions.keys.sorted() {
                try dext.registerTarget(targetID)
            }
        }
        say("\(sessions.count) target(s) registered: LUNs should appear as disks")
        dispatchMain()
    }

    private func every(_ ms: Int, on queue: DispatchQueue, _ body: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms))
        timer.setEventHandler(handler: body)
        timer.resume()
        timers.append(timer)
    }

    /// Targets outlive the daemon. Before any task is served, removes those an
    /// earlier one left under our ids that are not the same LUN: their I/O must
    /// never reach another disk.
    private func claimTargets() throws {
        for targetID in 0..<UInt64(ISCSIKIT_MAX_TARGETS) {
            let identity = sessions[targetID]?.identity ?? 0
            if try dext.claimTarget(targetID, identity: identity) { continue }
            let previous = try MountedDisk.snapshot(targets: [targetID])
            guard !previous.contains(where: { $0.mountPoint != nil || $0.openLeaf }) else {
                throw ISCSIError.libiscsi("target \(targetID) still has media in use by an earlier configuration")
            }
            say("target \(targetID): removing the disk of an earlier configuration")
            try dext.unregisterTarget(targetID)
            guard waitUntil(seconds: 15, { try self.dext.claimTarget(targetID, identity: identity) }) else {
                throw ISCSIError.libiscsi("target \(targetID) is still in use by another LUN")
            }
        }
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
        let probe = LibiscsiTransport(url: session.url, queue: session.queue, endEarlierCommands: false) { initiator in
            let capacity = try initiator.readCapacity(lun: session.url.lun)
            session.identity = try initiator.identity(of: session.url, capacity: capacity)
            let device = try initiator.inquiry(lun: session.url.lun)
            let gib = String(format: "%.1f", Double(capacity.bytes) / 1_073_741_824)
            say("target \(session.targetID): \(device), \(session.url.description), \(gib) GiB")
        }
        defer { probe.close() }
        try probe.login()
    }

    /// A LUN that is not the one we knew at that address is served read only.
    private func checkKnownDisks(_ sessions: [Session], at path: URL) throws {
        let before = try KnownDisks.load(from: path)
        var known = before
        for session in sessions {
            let key = KnownDisks.key(target: session.url.target, lun: session.url.lun)
            guard !known.recognize(session.identity, at: key) else { continue }
            session.allowWrites = false
            logError("target \(session.targetID): not the disk seen here before, or its size changed; "
                     + "read only until you confirm it in the app")
        }
        if known != before { try known.save(to: path) }
    }

    private func start(_ session: Session) throws {
        let targetID = session.targetID
        let allowWrites = session.allowWrites
        session.worker = SessionWorker(
            makeTransport: {
                LibiscsiTransport(url: session.url, queue: session.queue,
                                  endEarlierCommands: allowWrites) { initiator in
                    let capacity = try initiator.readCapacity(lun: session.url.lun)
                    // The kernel still believes in the first one.
                    guard try initiator.identity(of: session.url, capacity: capacity) == session.identity else {
                        throw ISCSIError.libiscsi("this is not the same LUN, or its size changed; "
                                                  + "restart the daemon")
                    }
                }
            },
            runLater: { session.queue.async(execute: $0) },
            now: Self.milliseconds,
            log: { [weak self] text in
                logError("target \(targetID): \(text)")
                self?.trace.note("target \(targetID): \(text)")
            },
            report: { [weak self] in self?.report($0, $1) })
        try session.worker.start()
        let timer = DispatchSource.makeTimerSource(queue: session.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak session] in session?.worker.tick() }
        timer.resume()
        session.timer = timer
    }

    // MARK: - From the dext (dextQueue)

    private func takeTask(_ taskID: UInt64, seq: UInt64) {
        guard acceptingTasks else {
            // Still pending in the dext. Only its target drain can end it.
            trace.routine("StopPending", seq: seq, task: taskID)
            return
        }
        let descriptor: ISCSIKitTaskDescriptor, received: Data?
        do {
            (descriptor, received) = try dext.dequeueTask(taskID, seq: seq)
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
            deadline: descriptor.deadlineNs / 1_000_000)
        if traceTasks {
            trace.daemon("Command", seq: seq, task: taskID, "cdb=\"\(CDB.describe(cdb))\"")
        }
        guard received != nil else {
            report(command, .transportFailure("the data to write did not arrive"))
            return
        }
        guard let session = sessions[descriptor.targetID] else {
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
            waiting = try dext.listPending(minAgeMs: 2000)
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
            // A write moved only what the target accepted: nothing unless GOOD.
            response.bytesTransferred = command.direction == .write
                ? (result.status == 0 ? UInt64(max(0, Int(command.transferLength) - result.residual)) : 0)
                : UInt64(dataIn.count)
            withUnsafeMutableBytes(of: &response.sense) { buffer in
                response.senseLength = UInt8(result.sense.copyBytes(to: buffer))
            }
        case .transportFailure(let reason):
            trace.daemon("TransportError", seq: command.seq, task: command.taskID, "error=\"\(reason)\"")
            response.outcome = UInt8(kISCSIKitOutcomeTransport.rawValue)
        case .timedOut(let sent):
            trace.daemon("TransportError", seq: command.seq, task: command.taskID,
                         "error=\"timed out, \(sent ? "sent: result unknown" : "never sent")\"")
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
            try dext.completeTask(response, dataIn: dataIn)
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
                let batch = try dext.readEvents(from: dextEventIndex)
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
        guard let now = try? dext.stats() else { return }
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
            for session in sessions.values {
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
        guard !stopping else { return }
        stopping = true
        say("shutting down")
        if let reason = MountedDisk.prepare(targets: Set(sessions.keys), unreachable: silentTarget) {
            logError("not stopping: \(reason)")
            stopping = false
            return
        }
        // The driver ends every outstanding task when removal starts. First
        // finish dequeued commands while it can still accept their replies.
        // If a login or dequeue is stuck, exit for a fresh daemon instead
        // of racing the old worker against removal.
        guard closeSessions() else { leave(kExitRestart, closed: false) }
        for targetID in sessions.keys {
            do { try dext.unregisterTarget(targetID) } catch { logError("target \(targetID): \(error)") }
        }
        // Longer than the driver itself waits for a target's tasks (30 s).
        let end = ProcessInfo.processInfo.systemUptime + 35
        var code: Int32 = 0
        for targetID in sessions.keys.sorted()
        where !waitUntil(seconds: max(0, end - ProcessInfo.processInfo.systemUptime),
                         { try self.dext.claimTarget(targetID, identity: 0) }) {
            logError("target \(targetID) was not removed: its disk needs this daemon, or a restart of the Mac")
            code = kExitRestart
        }
        leave(code, closed: true)
    }

    /// Names a target that gives no sign of life within 10 s.
    private func silentTarget(_ targets: Set<UInt64>) -> String? {
        let end = DispatchTime.now() + 10
        let asked = targets.sorted().compactMap { id in sessions[id].map { (id, $0, DispatchSemaphore(value: 0)) } }
        for (_, session, answered) in asked {
            session.queue.async {
                session.worker.askPeer()
                Self.awaitAnswer(session, until: end, answered)
            }
        }
        for (id, _, answered) in asked where answered.wait(timeout: end) == .timedOut {
            return "target \(id) does not answer and has mounted volumes. Retry when it is back"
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
            guard !stopping else { return }
            stopping = true
            logError("the driver no longer accepts this daemon: \(error); restarting")
            leave(kExitRestart, closed: closeSessions())
        }
    }

    /// Every wait here is bounded: a session can be stuck logging in, and the
    /// driver takes no other daemon until this process is gone. Exiting closes
    /// the sockets and throws away what they had not sent.
    private func closeSessions() -> Bool {
        let admission = BoundedClose.Work(on: dextQueue) { [self] in acceptingTasks = false }
        return BoundedClose.run(sessions.values.map { session in
            BoundedClose.Work(on: session.queue) {
                session.timer?.cancel()
                session.worker.stop()
            }
        }, after: admission, within: 5)
    }

    private func leave(_ code: Int32, closed: Bool) -> Never {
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
        // Not exit(): it would flush stdio, and could wait for the disk again.
        _exit(code)
    }
}
