import Foundation

/// A transport that can log in away from the session's queue.
public protocol PathTransport: SCSITransport {
    /// The part of `login` that blocks. Nobody else may use the transport meanwhile.
    func prepare() throws
    /// The rest, on the session's queue.
    func activate() throws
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
///
/// `login` uses one path only, so that it never blocks for longer than a plain
/// one; after a failure, the next attempt is by another. The rest join later.
/// They do not reset the LUN, which would end the commands of the first, and need
/// not: what they had was ended by the reset of the first.
///
/// Everything runs on the session's queue, except `prepare` of the paths that join.
public final class MultipathTransport: SCSITransport {
    public static let maxPaths = 4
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
            dirty = Set(order)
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
        var inFlight = 0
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
            }
            let transport = make(index, session, true)
            do {
                try transport.prepare()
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
        path.inFlight += 1
        do {
            try path.transport.send(command) { [weak self] result in
                path.inFlight -= 1
                if case .failure = result { self?.failed(path) }
                completion(result)
            }
        } catch {
            path.inFlight -= 1
            failed(path)
            throw error
        }
    }

    @discardableResult public func keepAlive() throws -> Bool {
        var asked = true
        for path in active {
            do { asked = try path.transport.keepAlive() && asked } catch {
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
        let old = active
        active = []
        for path in old {
            if path.inFlight > 0 { paths.dirty.insert(path.session) }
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
    }

    private func add(_ index: Int, _ session: Int, _ transport: PathTransport) throws {
        let path = Path(index, session, transport)
        transport.isOverdue = { [weak self] in self?.isOverdue?() ?? true }
        transport.onFailure = { [weak self, weak path] reason in
            guard let self, let path, self.active.contains(where: { $0 === path }) else { return }
            if !self.leaveAside(path, reason) { self.onFailure?(reason) }
        }
        try transport.activate()
        active.append(path)
        onPaths(Set(active.map(\.index)))
    }

    /// False: the session cannot go on without it.
    private func leaveAside(_ path: Path, _ reason: String) -> Bool {
        paths.avoid(path.index)
        // A target that allows one session closes the old one when another path
        // joins. Trying again and again would leave neither working.
        if let last = paths.lastJoin, now() - last.at < Self.settled {
            paths.delay[last.path] = min(Self.joinDelayLimit, 4 * (paths.delay[last.path] ?? Self.joinDelay))
            paths.nextJoin[last.path] = now() + paths.delay[last.path]!
        }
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
        if let last = paths.lastJoin, now() - last.at >= Self.settled {
            paths.delay[last.path] = nil
            paths.lastJoin = nil
        }
        for index in paths.order where paths.joining[index] == nil && !active.contains(where: { $0.index == index })
            && (paths.nextJoin[index] ?? 0) <= now() {
            guard let session = paths.freeSession(besides: active.map(\.session)) else { return }
            paths.joining[index] = session
            let transport = make(index, session, false)
            let joined = Joining(transport)
            DispatchQueue.global().async { [queue] in
                let result = Result { try joined.transport.prepare() }
                queue.async { self.joined(index, joined.transport, result) }
            }
        }
    }

    /// Hands a transport over to another thread and back.
    private struct Joining: @unchecked Sendable {
        let transport: PathTransport
        init(_ transport: PathTransport) { self.transport = transport }
    }

    private func joined(_ index: Int, _ transport: PathTransport, _ result: Result<Void, Error>) {
        let session = paths.joining.removeValue(forKey: index)!
        guard !closed else { return transport.close() }
        do {
            try result.get()
            try add(index, session, transport)
            paths.lastJoin = (index, now())
            log("path \(index + 1) works")
        } catch {
            transport.close()
            paths.nextJoin[index] = now() + (paths.delay[index] ?? Self.joinDelay)
            log("path \(index + 1) does not work: \(error)")
        }
    }
}
