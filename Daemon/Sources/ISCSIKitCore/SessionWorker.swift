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
             0x42,  // UNMAP
             0x00, 0x12, 0x1A, 0x5A, 0x25, 0xA0: true  // TEST UNIT READY, INQUIRY, MODE SENSE, READ CAPACITY, REPORT LUNS
        default: isFlush
        }
    }
    /// SYNCHRONIZE CACHE. A target that restarted has lost what it had not
    /// written, and would still answer that all is safe.
    var isFlush: Bool { cdb.first == 0x35 || cdb.first == 0x91 }

    public init(seq: UInt64, taskID: UInt64, targetID: UInt64, clientEpoch: UInt64, cdb: Data,
                direction: Initiator.TransferDirection, transferLength: UInt32, payload: Data,
                deadline: UInt64, arrived: UInt64 = 0) {
        self.seq = seq
        self.taskID = taskID
        self.targetID = targetID
        self.clientEpoch = clientEpoch
        self.cdb = cdb
        self.direction = direction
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
/// newer; the rest is reported as failed. So is a flush, if the target was away
/// for long enough to have restarted. The kernel would retry most of
/// them, but not all: some writes reached the application as errors. During the
/// outage commands wait, until their deadline at most.
///
/// Repeating a write is safe for the same reason as the kernel's retry: `login`
/// has ended whatever the target still had, and since the write was never
/// reported, nobody has written newer data over it.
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
    private let report: Report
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
    /// When the target last answered anything.
    private var lastHeard: UInt64 = 0
    /// No NAS loses its cache and starts again in less.
    static let shortestRestart: UInt64 = 25_000
    public private(set) var recoveries = 0

    /// - Parameters:
    ///   - runLater: runs a block on the session's queue after the current one.
    ///   - now: milliseconds, monotonic.
    public init(makeTransport: @escaping () throws -> SCSITransport,
                runLater: @escaping (@escaping @Sendable () -> Void) -> Void,
                now: @escaping () -> UInt64,
                log: @escaping (String) -> Void = { _ in },
                onChange: @escaping (_ connected: Bool) -> Void = { _ in },
                report: @escaping Report) {
        self.makeTransport = makeTransport
        self.runLater = runLater
        self.now = now
        self.log = log
        self.onChange = onChange
        self.report = report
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
        } else if transport == nil || recoveryScheduled {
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
            } else {
                if transport.unansweredPings == 0 { lastHeard = time }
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
        lastHeard = now()
        onChange(true)
    }

    private func send(_ command: SCSICommand) {
        guard let transport else { return waiting.append(command) }
        let mine = generation
        onWire[command.seq] = command
        do {
            try transport.send(command) { [weak self] result in
                self?.finished(command.seq, generation: mine, result)
            }
        } catch {
            // Refused locally, so it never reached the wire.
            if onWire.removeValue(forKey: command.seq) != nil {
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
            lastHeard = now()
            report(command, .answered(raw))
        case .failure(let error):
            lost.append((command, "\(error)"))
            reset("\(error)")
        }
    }

    /// Closes the current transport. Completions it makes from now on belong to
    /// an old generation and are ignored: their commands are already in `lost`.
    private func drop(_ reason: String) {
        generation += 1
        lost += onWire.values.sorted { $0.seq < $1.seq }.map { ($0, reason) }
        onWire.removeAll()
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
        let heard = lastHeard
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
        let time = now()
        let mayHaveRestarted = time - heard >= Self.shortestRestart
        var again: [SCSICommand] = [], ended: [(command: SCSICommand, reason: String)] = []
        for entry in lost.sorted(by: { $0.command.seq < $1.command.seq }) {
            let command = entry.command
            if command.canRepeat, !command.isRepeat, command.deadline > time, !(command.isFlush && mayHaveRestarted) {
                again.append(command)
            } else {
                ended.append(entry)
            }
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
