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

    public init(seq: UInt64, taskID: UInt64, targetID: UInt64, clientEpoch: UInt64, cdb: Data,
                direction: Initiator.TransferDirection, transferLength: UInt32, payload: Data,
                deadline: UInt64) {
        self.seq = seq
        self.taskID = taskID
        self.targetID = targetID
        self.clientEpoch = clientEpoch
        self.cdb = cdb
        self.direction = direction
        self.transferLength = transferLength
        self.payload = payload
        self.deadline = deadline
    }
}

public enum CommandOutcome: Sendable {
    /// The target answered.
    case answered(Initiator.RawResult)
    /// The session was lost before an answer, or the command was never sent.
    case transportFailure(String)
    case timedOut
}

/// One logged-in connection. Used once: after `close` a new one is made.
public protocol SCSITransport: AnyObject {
    /// Logs in. Blocks for a few seconds at most.
    func login() throws
    /// Queues a command. The completion may run at any later point, also from
    /// inside `close`.
    func send(_ command: SCSICommand,
              completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws
    /// Called once a second. Throws when the peer has stopped answering.
    func keepAlive() throws
    /// Drops the connection; nothing sent on it is ever sent again.
    func close()
    /// The connection broke. May be called from inside `send` or a completion.
    var onFailure: ((String) -> Void)? { get set }
}

/// Runs one target's commands and survives losing its session.
///
/// Every submitted command is reported exactly once. Commands on the wire when
/// a session is lost are never resent: whether the target ran them is unknown,
/// and the kernel retries what it wants. A retry can only go out on a new
/// session, and logging in with the same ISID makes the target drop the old one,
/// so a late write never lands on top of it. Lost commands are reported once the
/// new session is up, or at their deadline: reporting them earlier would burn
/// the kernel's few retries during the outage. Commands not yet sent wait.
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

    private var transport: SCSITransport?
    private var generation = 0
    private var onWire: [UInt64: SCSICommand] = [:]
    private var lost: [(command: SCSICommand, reason: String)] = []
    private var waiting: [SCSICommand] = []
    private var recoveryScheduled = false
    private var failedLogins = 0
    private var nextLogin: UInt64 = 0
    private var stopped = false
    public private(set) var recoveries = 0

    /// - Parameters:
    ///   - runLater: runs a block on the session's queue after the current one.
    ///   - now: milliseconds, monotonic.
    public init(makeTransport: @escaping () throws -> SCSITransport,
                runLater: @escaping (@escaping @Sendable () -> Void) -> Void,
                now: @escaping () -> UInt64,
                log: @escaping (String) -> Void = { _ in },
                report: @escaping Report) {
        self.makeTransport = makeTransport
        self.runLater = runLater
        self.now = now
        self.log = log
        self.report = report
    }

    public var inFlight: Int { onWire.count }
    public var isConnected: Bool { transport != nil }

    /// First login; an error here is the caller's to handle.
    public func start() throws {
        try connect()
    }

    public func submit(_ command: SCSICommand) {
        if stopped {
            report(command, .transportFailure("session closed"))
        } else if command.deadline <= now() {
            report(command, .timedOut)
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
        do {
            try fresh.login()
        } catch {
            fresh.onFailure = nil
            fresh.close()
            throw error
        }
        transport = fresh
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
        do {
            try connect()
        } catch {
            failedLogins += 1
            let delay = min(15_000, UInt64(500) << UInt64(min(failedLogins, 5)))
            nextLogin = now() + delay
            recoveryScheduled = false
            log("login failed (\(failedLogins)): \(error); next try in \(delay) ms")
            expire()
            return
        }
        failedLogins = 0
        recoveryScheduled = false
        log("session restored; \(lost.count) command(s) failed back, \(waiting.count) waiting")
        let ended = lost, ready = waiting
        lost.removeAll()
        waiting.removeAll()
        for entry in ended { report(entry.command, .transportFailure(entry.reason)) }
        for command in ready { submit(command) }
    }

    /// Without a session there is nothing better to wait for than the deadline.
    private func expire() {
        let time = now()
        let ended = lost.map(\.command).filter { $0.deadline <= time }
            + waiting.filter { $0.deadline <= time }
        guard !ended.isEmpty else { return }
        lost.removeAll { $0.command.deadline <= time }
        waiting.removeAll { $0.deadline <= time }
        for command in ended { report(command, .timedOut) }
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
