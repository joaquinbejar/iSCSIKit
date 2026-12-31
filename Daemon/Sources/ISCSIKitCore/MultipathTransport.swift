import Foundation

/// A transport that can log in away from the session's queue.
public protocol PathTransport: SCSITransport {
    /// The part of `login` that blocks. Nobody else may use the transport meanwhile.
    func prepare() throws
    /// The rest, on the session's queue.
    func activate() throws
    /// Which one of the target's answered. The same for all if it does not say.
    var portalGroup: Int { get }
}

/// Several logins to the same LUN, by different ways, that work as one session.
///
/// Each command goes by the path with the fewest on the wire. A path that fails
/// with nothing on the wire is left aside, and nobody notices. With something on
/// the wire, the whole session is lost, as with a single path: nobody knows what
/// the target ran. What is left of it ends in two steps, both through a path that
/// works: logging in with the ISID of each session that had something on the wire,
/// so that the target drops that session and what it had not read yet, and then a
/// LOGICAL UNIT RESET. `SessionWorker` sends it all again afterwards, in order.
/// For the first step, sessions do not belong to a path: any path can take any ISID.
/// The target does it only within a portal group, so all the paths must be in one.
///
/// `login` uses one path only, so that it never blocks for longer than a plain
/// one; after a failure, the next attempt is by another. The rest join later.
/// They do not reset the LUN, which would end the commands of the first, and need
/// not: what they had was ended by the reset of the first. A path that has logged
/// in waits until another one, already in use, gets an answer to something sent
/// after that login. Without it, the target could have restarted in between and
/// lost writes that it had answered: the path in use would be left aside, and
/// nobody would repeat them.
///
/// Everything runs on the session's queue, except `prepare` of the paths that join.
public final class MultipathTransport: SCSITransport {
    public static let maxPaths = 4
    /// Pings, one per second. Alone, a path gets more time (`LibiscsiTransport`).
    static let silent = 5
    static let joinDelay: UInt64 = 15_000, joinDelayLimit: UInt64 = 21_600_000, settled: UInt64 = 30_000

    /// What is known of the paths; it outlives each session. Only on the queue.
    public final class Paths {
        /// The next login is by the first.
        private(set) var order: [Int]
        fileprivate var nextJoin: [Int: UInt64] = [:]
        fileprivate var delay: [Int: UInt64] = [:]
        fileprivate var lastJoin: (path: Int, at: UInt64)?
        /// Path and session of each login under way, also for a transport already closed.
        fileprivate var joining: [Int: Int] = [:]
        /// Sessions that may have left commands at the target. At first, those of
        /// a daemon that died.
        fileprivate var dirty: Set<Int>

        public init(count: Int) {
            order = Array(0..<count)
            // It may have had more paths than now.
            dirty = Set(0..<MultipathTransport.maxPaths)
        }
        /// That of the first login.
        private var portalGroup: Int?
        /// The paths that were in it.
        private var members: Set<Int> = []
        fileprivate func check(_ transport: PathTransport, by path: Int, isOnly: Bool = false) throws {
            let group = transport.portalGroup
            // It has changed at the target, and no other path is in use.
            if isOnly, group != portalGroup, members.contains(path) {
                portalGroup = nil
                members = []
            }
            guard portalGroup == nil || portalGroup == group else {
                throw ISCSIError.libiscsi("this address is in another portal group of the target")
            }
            portalGroup = group
            members.insert(path)
        }

        fileprivate func freeSession(besides active: [Int]) -> Int? {
            order.indices.first { !active.contains($0) && !joining.values.contains($0) }
        }

        var isIdle: Bool { joining.isEmpty }
        public func prefer(_ path: Int) { order = [path] + order.filter { $0 != path } }
        func avoid(_ path: Int) { order = order.filter { $0 != path } + [path] }
    }

    private final class Path {
        let index: Int
        let session: Int
        let transport: PathTransport
        var since: UInt64 = 0
        var inFlight: Int { deadlines.count }
        /// Of each command on the wire.
        var deadlines: [UInt64: UInt64] = [:]
        var flushes: Set<UInt64> = []
        /// The value of `epoch` when a ping without an answer was sent.
        var asked: Int?
        init(_ index: Int, _ session: Int, _ transport: PathTransport) {
            self.index = index
            self.session = session
            self.transport = transport
        }
    }

    private let paths: Paths
    private let make: Factory
    private let queue: DispatchQueue
    private let now: () -> UInt64
    private let log: (String) -> Void
    private let onPaths: (Set<Int>) -> Void
    private var active: [Path] = []
    private var closed = false
    /// Logged in, and waiting for the proof that it is the same start of the target.
    private var candidates: [(epoch: Int, path: Int, transport: PathTransport)] = []
    private var epoch = 0

    public var onFailure: ((String) -> Void)?
    public var isOverdue: (() -> Bool)?

    /// Makes a transport by one path, with the ISID of one session.
    public typealias Factory = (_ path: Int, _ session: Int, _ endEarlierCommands: Bool) -> PathTransport

    /// - Parameters:
    ///   - onPaths: the paths that work, each time they change.
    public init(paths: Paths, queue: DispatchQueue, now: @escaping () -> UInt64,
                log: @escaping (String) -> Void = { _ in },
                onPaths: @escaping (Set<Int>) -> Void = { _ in },
                make: @escaping Factory) {
        self.paths = paths
        self.queue = queue
        self.now = now
        self.log = log
        self.onPaths = onPaths
        self.make = make
    }

    public func login() throws {
        let index = paths.order[0]
        let session = paths.freeSession(besides: []) ?? 0
        do {
            for old in paths.dirty.sorted() where old != session {
                let transport = make(index, old, false)
                defer { transport.close() }
                try transport.prepare()
                try paths.check(transport, by: index, isOnly: true)
            }
            let transport = make(index, session, true)
            do {
                try transport.prepare()
                try paths.check(transport, by: index, isOnly: true)
                try add(index, session, transport)
            } catch {
                transport.close()
                throw error
            }
            paths.dirty = []
        } catch {
            paths.avoid(index)
            throw error
        }
    }

    public func send(_ command: SCSICommand,
                     completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws {
        guard let path = active.min(by: { $0.inFlight < $1.inFlight }) else { throw ISCSIError.libiscsi("not connected") }
        path.deadlines[command.seq] = command.deadline
        if command.isFlush { path.flushes.insert(command.seq) }
        let sent = epoch
        do {
            try path.transport.send(command) { [weak self] result in
                path.deadlines[command.seq] = nil
                path.flushes.remove(command.seq)
                switch result {
                case .failure: self?.failed(path)
                case .success: self?.proven(sent)
                }
                completion(result)
            }
        } catch {
            path.deadlines[command.seq] = nil
            path.flushes.remove(command.seq)
            failed(path)
            throw error
        }
    }

    @discardableResult public func keepAlive() throws -> Bool {
        var asked = true
        for path in active {
            if let before = path.asked, path.transport.unansweredPings == 0 {
                path.asked = nil
                proven(before)
            }
            do {
                // Another one answers, so it is not the target that is busy. But a
                // flush can take long, and some answer nothing else there meanwhile.
                if path.flushes.isEmpty, path.transport.unansweredPings >= Self.silent,
                   active.contains(where: { $0 !== path && $0.transport.unansweredPings <= 1 }) {
                    throw ISCSIError.libiscsi("path \(path.index + 1) stopped answering")
                }
                let isAsked = try path.transport.keepAlive()
                if isAsked, path.asked == nil { path.asked = epoch }
                asked = isAsked && asked
            } catch {
                guard leaveAside(path, "\(error)") else { throw error }
            }
        }
        joinOthers()
        return asked
    }

    /// Of the path that answers best: one is enough to reach the target.
    public var unansweredPings: Int { active.map(\.transport.unansweredPings).min() ?? 0 }

    public func close() {
        closed = true
        let old = active, waiting = candidates
        active = []
        candidates = []
        for one in waiting {
            paths.joining[one.path] = nil
            one.transport.close()
        }
        for path in old {
            if path.inFlight > 0 { paths.dirty.insert(path.session) }
            // It answers pings, but not everything.
            if path.deadlines.values.contains(where: { $0 <= now() }) { paths.avoid(path.index) }
            path.transport.onFailure = nil
            path.transport.close()
        }
        if !old.isEmpty { onPaths([]) }
    }

    // MARK: -

    private func failed(_ path: Path) {
        guard !closed else { return }  // `close` knows what it cancels
        paths.dirty.insert(path.session)
        paths.avoid(path.index)
        blameLastJoin(for: path)
    }

    /// A target that allows one session closes the old one when another path
    /// logs in. Trying again and again would leave neither working.
    /// Such a target closes the connection. One that goes silent has another
    /// problem, and the path that logged in last has nothing to do with it.
    private func blameLastJoin(for path: Path) {
        guard let last = paths.lastJoin, now() - last.at < Self.settled,
              last.path == path.index || path.transport.unansweredPings < Self.silent else { return }
        paths.lastJoin = nil
        let delay = min(Self.joinDelayLimit, 4 * (paths.delay[last.path] ?? Self.joinDelay))
        paths.delay[last.path] = delay
        paths.nextJoin[last.path] = now() + delay
    }

    private func add(_ index: Int, _ session: Int, _ transport: PathTransport) throws {
        let path = Path(index, session, transport)
        transport.isOverdue = { [weak self] in self?.isOverdue?() ?? true }
        transport.onFailure = { [weak self, weak path] reason in
            guard let self, let path, self.active.contains(where: { $0 === path }) else { return }
            if !self.leaveAside(path, reason) { self.onFailure?(reason) }
        }
        try transport.activate()
        path.since = now()
        active.append(path)
        onPaths(Set(active.map(\.index)))
    }

    /// False: the session cannot go on without it.
    private func leaveAside(_ path: Path, _ reason: String) -> Bool {
        paths.avoid(path.index)
        blameLastJoin(for: path)
        guard path.inFlight == 0, active.count > 1 else { return false }
        active.removeAll { $0 === path }
        paths.nextJoin[path.index] = max(paths.nextJoin[path.index] ?? 0, now() + Self.joinDelay)
        log("path \(path.index + 1) lost: \(reason); going on without it")
        path.transport.onFailure = nil
        // Not from inside its own callback.
        queue.async { path.transport.close() }
        onPaths(Set(active.map(\.index)))
        return true
    }

    private func joinOthers() {
        guard paths.joining.isEmpty else { return }  // one at a time, to know which one to blame
        if let last = paths.lastJoin, now() - last.at >= Self.settled { paths.lastJoin = nil }
        // They work together, so none of them breaks the others.
        if active.count > 1, active.allSatisfy({ now() - $0.since >= Self.settled }) {
            for path in active { paths.delay[path.index] = nil }
        }
        for index in paths.order where paths.joining[index] == nil && !active.contains(where: { $0.index == index })
            && (paths.nextJoin[index] ?? 0) <= now() {
            guard let session = paths.freeSession(besides: active.map(\.session)) else { return }
            paths.joining[index] = session
            paths.lastJoin = (index, now())
            let transport = make(index, session, false)
            let joined = Joining(transport)
            DispatchQueue.global().async { [queue] in
                let result = Result { try joined.transport.prepare() }
                queue.async { self.joined(index, joined.transport, result) }
            }
            return
        }
    }

    /// Hands a transport over to another thread and back.
    private struct Joining: @unchecked Sendable {
        let transport: PathTransport
        init(_ transport: PathTransport) { self.transport = transport }
    }

    private func joined(_ index: Int, _ transport: PathTransport, _ result: Result<Void, Error>) {
        guard !closed else {
            paths.joining[index] = nil
            return transport.close()
        }
        if case .failure(let error) = result { return refused(index, transport, error) }
        do { try paths.check(transport, by: index) } catch { return refused(index, transport, error) }
        epoch += 1
        candidates.append((epoch, index, transport))
    }

    /// Something sent when `epoch` had this value has got its answer.
    private func proven(_ sent: Int) {
        guard candidates.contains(where: { $0.epoch <= sent }), !closed else { return }
        let ready = candidates.filter { $0.epoch <= sent }
        candidates.removeAll { $0.epoch <= sent }
        for one in ready {
            do {
                try add(one.path, paths.joining[one.path]!, one.transport)
                paths.joining[one.path] = nil
                if paths.lastJoin?.path == one.path { paths.lastJoin = (one.path, now()) }
                log("path \(one.path + 1) works")
            } catch {
                refused(one.path, one.transport, error)
            }
        }
    }

    private func refused(_ index: Int, _ transport: PathTransport, _ error: Error) {
        paths.joining[index] = nil
        if paths.lastJoin?.path == index { paths.lastJoin = nil }
        transport.close()
        paths.nextJoin[index] = max(paths.nextJoin[index] ?? 0, now() + (paths.delay[index] ?? Self.joinDelay))
        log("path \(index + 1) does not work: \(error)")
    }
}
