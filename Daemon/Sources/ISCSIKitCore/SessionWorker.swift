import Foundation

/// One SCSI task taken from the dext. `seq` identifies it for the dext's life.
public struct SCSICommand: Sendable {
    public var seq: UInt64
    public var taskID: UInt64
    public var targetID: UInt64
    public var clientEpoch: UInt64
    public var cdb: Data
    public var direction: Initiator.TransferDirection
    public var transferLength: UInt32
    public var payload: Data
    /// In the worker's clock, milliseconds.
    public var deadline: UInt64
    /// When it arrived, microseconds.
    public var arrived: UInt64
    /// It was on the wire when a session was lost, and went out again.
    var isRepeat = false

    /// Running it twice in a row leaves the same as running it once.
    var canRepeat: Bool {
        switch cdb.first {
        case 0x08, 0x28, 0xA8, 0x88,  // READ
             0x0A, 0x2A, 0xAA, 0x8A,  // WRITE
             0x2E, 0xAE, 0x8E, 0x41, 0x93, 0x42,  // WRITE AND VERIFY, WRITE SAME, UNMAP
             0x00, 0x12, 0x1A, 0x5A, 0x25, 0xA0: true  // TEST UNIT READY, INQUIRY, MODE SENSE, READ CAPACITY, REPORT LUNS
        default: isFlush
        }
    }
    /// SYNCHRONIZE CACHE.
    var isFlush: Bool { cdb.first == 0x35 || cdb.first == 0x91 }

    public init(seq: UInt64, taskID: UInt64, targetID: UInt64, clientEpoch: UInt64, cdb: Data,
                direction: Initiator.TransferDirection, transferLength: UInt32, payload: Data,
                deadline: UInt64, arrived: UInt64 = 0) {
        self.seq = seq
        self.taskID = taskID
        self.targetID = targetID
        self.clientEpoch = clientEpoch
        self.cdb = cdb
        // macOS calls WRITE SAME without data a write, and TrueNAS refuses it so.
        self.direction = transferLength == 0 ? .none : direction
        self.transferLength = transferLength
        self.payload = payload
        self.deadline = deadline
        self.arrived = arrived
    }
}

public enum CommandOutcome: Sendable {
    /// The target answered.
    case answered(Initiator.RawResult)
    /// The session was lost before an answer, or the command was never sent.
    case transportFailure(String)
    /// No answer by the deadline. `sent`: it had left this Mac, so the target may
    /// have run it, or may still do so until the next login succeeds.
    case timedOut(sent: Bool)
}

/// One logged-in connection. Used once: after `close` a new one is made.
public protocol SCSITransport: AnyObject {
    /// Logs in, and returns only once nothing sent on an earlier session can
    /// still be executed. Blocks for some seconds.
    func login() throws
    /// Queues a command. The completion may run at any later point, also from
    /// inside `close`.
    func send(_ command: SCSICommand,
              completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws
    /// Called once a second. Throws when the peer has stopped answering.
    /// False: no ping was sent, because earlier output is still queued.
    @discardableResult func keepAlive() throws -> Bool
    /// Pings sent on this connection that the peer has not answered yet.
    var unansweredPings: Int { get }
    /// Drops the connection; nothing sent on it is ever sent again.
    func close()
    /// The connection broke. May be called from inside `send` or a completion.
    var onFailure: ((String) -> Void)? { get set }
    /// Asked before writing queued output: true once a command on this session is
    /// past its deadline, and then nothing more may leave (the process may have
    /// been stopped for a while).
    var isOverdue: (() -> Bool)? { get set }
}

/// Runs one target's commands and survives losing its session.
///
/// Every submitted command is reported exactly once. When a session is lost,
/// whether the target ran the commands on the wire is unknown. Once the new
/// session is up, what can be repeated goes out again, once and before anything
/// newer; the rest is reported as failed. The kernel would retry most of them,
/// but not all: some writes reached the application as errors. During the outage
/// commands wait, until their deadline at most.
///
/// Repeating a write is safe for the same reason as the kernel's retry: `login`
/// has ended whatever the target still had, and since the write was never
/// reported, nobody has written newer data over it.
///
/// The target may also have restarted and lost writes that it had answered but
/// not flushed, and it would still say yes to the next flush. So those writes
/// are kept (`WriteJournal`) and written again, in order, before anything else.
///
/// Reporting a write as failed does not mean that the target will not run it.
/// What holds is the order: after a command is lost, nothing is sent until
/// `login` has succeeded, and that ends whatever the target still had. So a late
/// write can land before the kernel's retry, never on top of it. Holding the
/// report until then would add nothing to that, and an outage of one target
/// would make the driver cut off the daemon that serves all of them.
///
/// Not thread safe: everything runs on the session's queue. The transport is
/// never replaced from inside one of its callbacks.
public final class SessionWorker: @unchecked Sendable {
    public typealias Report = (SCSICommand, CommandOutcome) -> Void

    private let makeTransport: () throws -> SCSITransport
    private let runLater: (@escaping @Sendable () -> Void) -> Void
    private let now: () -> UInt64
    private let deliver: Report
    private let log: (String) -> Void
    private let onChange: (_ connected: Bool) -> Void

    private var transport: SCSITransport?
    private var generation = 0
    private var onWire: [UInt64: SCSICommand] = [:]
    private var lost: [(command: SCSICommand, reason: String)] = []
    private var waiting: [SCSICommand] = []
    private var recoveryScheduled = false
    private var failedLogins = 0
    private var nextLogin: UInt64 = 0
    private var stopped = false
    private var peerAsked = false
    private var journal: WriteJournal
    /// The part of the journal still to be written again on this session. Nil:
    /// none, and commands go straight out.
    private var replay: Replay?
    /// Our own flush on the wire, which the kernel knows nothing about.
    private var ownFlush: UInt64?
    private var nextOwnSeq = UInt64.max
    private var nextOwnFlush: UInt64 = 0

    private struct Replay {
        var next: ArraySlice<WriteJournal.Entry>
        var onWire: [Int: (entry: WriteJournal.Entry, deadline: UInt64)] = [:]
        /// The target is busy: nothing more until the next `tick`.
        var paused = false
    }
    static let replayTimeout: UInt64 = 30_000, replayDepth = 16, flushTimeout: UInt64 = 60_000
    public private(set) var recoveries = 0

    /// - Parameters:
    ///   - runLater: runs a block on the session's queue after the current one.
    ///   - now: milliseconds, monotonic.
    ///   - journalLimit: bytes answered and not flushed before we flush ourselves;
    ///     at twice as many, commands wait for that flush.
    public init(journalLimit: Int = 64 << 20, makeTransport: @escaping () throws -> SCSITransport,
                runLater: @escaping (@escaping @Sendable () -> Void) -> Void,
                now: @escaping () -> UInt64,
                log: @escaping (String) -> Void = { _ in },
                onChange: @escaping (_ connected: Bool) -> Void = { _ in },
                report: @escaping Report) {
        journal = WriteJournal(limit: journalLimit)
        self.makeTransport = makeTransport
        self.runLater = runLater
        self.now = now
        self.log = log
        self.onChange = onChange
        self.deliver = report
    }

    public var inFlight: Int { onWire.count }
    public var isConnected: Bool { transport != nil }

    /// Starts asking the peer for a sign of life. A lost cable is not noticed
    /// otherwise until the pings of `tick` run out.
    public func askPeer() { peerAsked = false }

    /// True once the peer has answered a ping sent after `askPeer`, or a new
    /// login. Call it until then: it sends the ping as soon as it can.
    public func peerAnswered() -> Bool {
        guard !stopped, !recoveryScheduled, let transport else { return false }
        if peerAsked { return transport.unansweredPings == 0 }
        do { peerAsked = try transport.keepAlive() } catch { reset("\(error)") }
        return false
    }

    /// First login. After an error `tick` tries again, unless the caller stops it.
    public func start() throws {
        try connect()
    }

    public func submit(_ command: SCSICommand) {
        if stopped {
            report(command, .transportFailure("session closed"))
        } else if command.deadline <= now() {
            report(command, .timedOut(sent: false))
        } else if [0x7F, 0x89, 0x8B, 0x9C].contains(command.cdb.first) {
            // COMPARE AND WRITE and others that change blocks in ways that cannot
            // be written again later. macOS does not use them.
            let sense = Data([0x70, 0, 5, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x20, 0, 0, 0, 0, 0])
            report(command, .answered(.init(status: 2, dataIn: Data(), sense: sense, residual: 0)))
        } else if transport == nil || recoveryScheduled || replay != nil || journal.isFull {
            waiting.append(command)
        } else {
            send(command)
        }
    }

    /// Replaces the session: after a failure, a timeout or system wake.
    public func reset(_ reason: String) {
        guard !recoveryScheduled, !stopped else { return }
        recoveryScheduled = true
        onChange(false)
        log("session lost: \(reason)")
        runLater { [weak self] in self?.recover(reason) }
    }

    /// Call about once a second.
    public func tick() {
        guard !stopped else { return }
        expire()
        guard !recoveryScheduled else { return }
        if let transport {
            let time = now()
            if let late = onWire.values.first(where: { $0.deadline <= time }) {
                reset("no answer to task \(late.taskID) seq \(late.seq) in time")
            } else if replay?.onWire.values.contains(where: { $0.deadline <= time }) == true {
                reset("no answer to a repeated write in time")
            } else {
                if replay?.paused == true {
                    replay!.paused = false
                    continueReplay()
                }
                flushIfFull()
                guard transport === self.transport, !recoveryScheduled else { return }
                do {
                    try transport.keepAlive()
                } catch {
                    reset("\(error)")
                }
            }
        } else if now() >= nextLogin {
            recoveryScheduled = true
            recover("retry")
        }
    }

    /// Closes the session and reports everything still held.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        drop("session closed")
        let ended = lost.map(\.command) + waiting
        lost.removeAll()
        waiting.removeAll()
        for command in ended { report(command, .transportFailure("session closed")) }
    }

    // MARK: -

    /// macOS sends reads and writes again by itself, but a flush without an
    /// answer reaches the application as an error at once. The one answer it
    /// repeats a flush for, three times, is TASK SET FULL. A flush can always
    /// run again, and until one succeeds nobody is told that the data is safe.
    private func report(_ command: SCSICommand, _ outcome: CommandOutcome) {
        guard command.isFlush, !stopped else { return deliver(command, outcome) }
        switch outcome {
        case .answered(let raw):
            let aborted = raw.status == 2 && raw.sense.count > 2 && raw.sense[raw.sense.startIndex + 2] & 0x0F == 0x0B
            guard raw.isPassing || aborted else { return deliver(command, outcome) }
        case .transportFailure, .timedOut: break
        }
        log("a flush did not finish; macOS is asked to repeat it")
        deliver(command, .answered(.init(status: 0x28, dataIn: Data(), sense: Data(), residual: 0)))
    }

    private func connect() throws {
        let fresh = try makeTransport()
        generation += 1
        let mine = generation
        fresh.onFailure = { [weak self] reason in
            guard let self, self.generation == mine else { return }
            self.reset(reason)
        }
        fresh.isOverdue = { [weak self] in
            guard let self, self.generation == mine else { return true }
            let time = self.now()
            return self.onWire.values.contains { $0.deadline <= time }
                || self.replay?.onWire.values.contains { $0.deadline <= time } == true
        }
        do {
            try fresh.login()
        } catch {
            fresh.onFailure = nil
            fresh.close()
            throw error
        }
        transport = fresh
        peerAsked = true
        onChange(true)
    }

    private func send(_ command: SCSICommand) {
        guard let transport else { return waiting.append(command) }
        if command.isFlush, command.seq != ownFlush, journal.mustFailFlush() {
            log("a flush fails: the target would not take or keep earlier writes")
            // MEDIUM ERROR, write error. A failed transport would only be tried again.
            let sense = Data([0x70, 0, 3, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x0C, 0, 0, 0, 0, 0])
            return report(command, .answered(.init(status: 2, dataIn: Data(), sense: sense, residual: 0)))
        }
        let mine = generation
        if command.isFlush { journal.flushSent(command) }
        onWire[command.seq] = command
        do {
            try transport.send(command) { [weak self] result in
                self?.finished(command.seq, generation: mine, result)
            }
        } catch {
            // Refused locally, so it never reached the wire.
            if onWire.removeValue(forKey: command.seq) != nil, command.seq != ownFlush {
                report(command, .transportFailure("\(error)"))
            }
            reset("\(error)")
        }
    }

    private func finished(_ seq: UInt64, generation mine: Int,
                          _ result: Result<Initiator.RawResult, Error>) {
        guard mine == generation, let command = onWire.removeValue(forKey: seq) else { return }
        switch result {
        case .success(let raw):
            let held = journal.isFull
            journal.answered(command, raw)
            if seq == ownFlush {
                ownFlush = nil
                if raw.status != 0 { nextOwnFlush = now() + 2_000 }
            } else {
                report(command, .answered(raw))
            }
            flushIfFull()
            if held, !journal.isFull, transport != nil, !recoveryScheduled {
                let ready = waiting
                waiting.removeAll()
                for command in ready { submit(command) }
            }
        case .failure(let error):
            lost.append((command, "\(error)"))
            reset("\(error)")
        }
    }

    /// The kernel can go for gigabytes without a flush; the journal cannot.
    private func flushIfFull() {
        guard journal.wantsFlush, ownFlush == nil, replay == nil, now() >= nextOwnFlush, transport != nil, !recoveryScheduled, !stopped else { return }
        let seq = nextOwnSeq
        nextOwnSeq -= 1
        ownFlush = seq
        send(SCSICommand(seq: seq, taskID: 0, targetID: 0, clientEpoch: 0, cdb: Data([0x35] + [UInt8](repeating: 0, count: 9)),
                         direction: .none, transferLength: 0, payload: Data(), deadline: now() + Self.flushTimeout))
    }

    /// Closes the current transport. Completions it makes from now on belong to
    /// an old generation and are ignored: their commands are already in `lost`.
    private func drop(_ reason: String) {
        generation += 1
        lost += onWire.values.sorted { $0.seq < $1.seq }.map { ($0, reason) }
        onWire.removeAll()
        if let own = ownFlush { lost.removeAll { $0.command.seq == own } }
        ownFlush = nil
        replay = nil
        journal.sessionLost()
        let old = transport
        transport = nil
        old?.onFailure = nil
        old?.close()
    }

    private func recover(_ reason: String) {
        guard !stopped else { return }
        recoveries += 1
        drop(reason)
        // Logging in may block for a while; what is due does not wait for it.
        expire()
        do {
            try connect()
        } catch {
            failedLogins += 1
            let delay = min(5_000, UInt64(500) << UInt64(min(failedLogins, 5)))
            nextLogin = now() + delay
            recoveryScheduled = false
            log("login failed (\(failedLogins)): \(error); next try in \(delay) ms")
            expire()
            return
        }
        failedLogins = 0
        recoveryScheduled = false
        let entries = journal.entries
        guard !entries.isEmpty else { return release() }
        log("writing again \(entries.count) write(s) not flushed yet, \(journal.bytes / 1024) KiB")
        replay = Replay(next: entries[...])
        continueReplay()
    }

    /// In order where they overlap, some at a time where they do not.
    private func continueReplay() {
        let mine = generation
        while let transport, mine == generation, !recoveryScheduled, let entry = replay?.next.first, !replay!.paused,
              replay!.onWire.count < Self.replayDepth, !replay!.onWire.values.contains(where: { $0.entry.blocks.overlaps(entry.blocks) }) {
            replay!.next.removeFirst()
            replay!.onWire[entry.number] = (entry, now() + Self.replayTimeout)
            do {
                try transport.send(entry.command) { [weak self] result in
                    self?.replayed(entry, generation: mine, result)
                }
            } catch {
                return reset("\(error)")
            }
        }
        guard mine == generation, !recoveryScheduled, let replay, replay.next.isEmpty, replay.onWire.isEmpty else { return }
        self.replay = nil
        release()
    }

    private func replayed(_ entry: WriteJournal.Entry, generation mine: Int, _ result: Result<Initiator.RawResult, Error>) {
        guard mine == generation, replay?.onWire.removeValue(forKey: entry.number) != nil else { return }
        switch result {
        case .failure(let error):
            return reset("\(error)")
        case .success(let raw) where raw.status == 0: break
        case .success(let raw) where raw.isPassing:
            // What waits meanwhile fails at its deadline, as in an outage.
            replay!.next.insert(entry, at: replay!.next.startIndex)
            replay!.paused = true
        case .success(let raw):
            log("a write could not be repeated: status \(raw.status)")
            journal.couldNotRepeat(entry)
        }
        continueReplay()
    }

    /// The session is as good as the lost one: what waited for it goes out.
    private func release() {
        let time = now()
        var again: [SCSICommand] = [], ended: [(command: SCSICommand, reason: String)] = []
        for entry in lost.sorted(by: { $0.command.seq < $1.command.seq }) {
            let command = entry.command
            if command.canRepeat, !command.isRepeat, command.deadline > time { again.append(command) } else { ended.append(entry) }
        }
        let ready = waiting
        log("session restored; \(again.count) command(s) sent again, \(ended.count) failed back, \(waiting.count) waiting")
        lost.removeAll()
        waiting.removeAll()
        for entry in ended { report(entry.command, .transportFailure(entry.reason)) }
        for var command in again {
            command.isRepeat = true
            submit(command)
        }
        for command in ready { submit(command) }
        flushIfFull()
    }

    /// Without a session there is nothing better to wait for than the deadline.
    private func expire() {
        let time = now()
        let sent = lost.map(\.command).filter { $0.deadline <= time }
        let unsent = waiting.filter { $0.deadline <= time }
        guard !sent.isEmpty || !unsent.isEmpty else { return }
        lost.removeAll { $0.command.deadline <= time }
        waiting.removeAll { $0.deadline <= time }
        for command in sent { report(command, .timedOut(sent: true)) }
        for command in unsent { report(command, .timedOut(sent: false)) }
    }
}

/// What to do when the dext does not accept a completion.
public enum CompletionError: Equatable, Sendable {
    /// The task is already closed (deadline, disconnect): nothing to do.
    case stale
    /// The dext has cut this daemon off, or is gone: close everything and exit.
    case detached
    /// Report the task as failed instead; its data could not be delivered.
    case failTask

    public init(code: UInt32) {
        switch code {
        case 0xE000_02F0: self = .stale       // kIOReturnNotFound
        case 0xE000_02D9,                     // kIOReturnNotAttached
             0xE000_02D8,                     // kIOReturnNotReady
             0xE000_02D7,                     // kIOReturnOffline
             0xE000_02CD,                     // kIOReturnNotOpen
             0xE000_02C0,                     // kIOReturnNoDevice
             0x1000_0003,                     // MACH_SEND_INVALID_DEST
             0xFFFF_FECC: self = .detached    // MIG_SERVER_DIED
        default: self = .failTask
        }
    }
}

/// Closing things that may be stuck.
public enum BoundedClose {
    public struct Work: Sendable {
        let queue: DispatchQueue
        let body: @Sendable () -> Void

        public init(on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.body = body
        }
    }

    /// Runs each block on its queue and waits for all of them, at most `seconds`.
    /// False: some have not finished. They are left behind; the caller is about
    /// to exit, and that closes what they held.
    /// An optional first block closes admission on the producer's queue.
    /// Consumers run only after that block, under the same time budget.
    public static func run(_ work: [Work], after first: Work? = nil, within seconds: Double) -> Bool {
        let deadline = DispatchTime.now() + seconds
        let group = DispatchGroup()
        if let first {
            first.queue.async(group: group, execute: first.body)
            guard group.wait(timeout: deadline) == .success else { return false }
        }
        for item in work { item.queue.async(group: group, execute: item.body) }
        return group.wait(timeout: deadline) == .success
    }
}
