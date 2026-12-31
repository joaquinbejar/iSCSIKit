import CLibISCSI
import CryptoKit
import Foundation

extension Initiator.TargetURL {
    /// Names the LUN's address, independently of portal and credentials. Never 0.
    public var identity: UInt64 {
        let digest = SHA256.hash(data: Data("\(target)\n\(lun)".utf8))
        return digest.prefix(8).reduce(0) { $0 << 8 | UInt64($1) } | 1
    }

    /// The same LUN on the same Mac always logs in with the same ISID, so even
    /// a restarted daemon takes over the session of the one that died.
    /// Sessions at the same time need one each, or the target would close one to
    /// open the other.
    public func sessionID(_ number: Int = 0) -> UInt32 {
        var id = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        gethostuuid(&id, &wait)
        let digest = SHA256.hash(data: Data(id) + Data("\(target)\n\(lun)\(number == 0 ? "" : "\n\(number)")".utf8))
        return digest.prefix(3).reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// `SCSITransport` over one libiscsi context, driven by dispatch sources on the
/// session's queue. All calls must come from that queue.
public final class LibiscsiTransport: PathTransport {
    static let loginTimeout: Int32 = 5
    /// One ping per second; this many without an answer means a dead peer.
    static let maxUnansweredPings = 10

    private let url: Initiator.TargetURL
    private let session: Int
    private let queue: DispatchQueue
    private var initiator: Initiator?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var writerActive = false
    public var onFailure: ((String) -> Void)?
    public var isOverdue: (() -> Bool)?
    private let endEarlierCommands: Bool
    /// Runs after each login, before anything that changes the target.
    private let onLogin: (Initiator) throws -> Void

    /// - Parameter endEarlierCommands: make the target confirm, at every login,
    ///   that nothing sent before is left to run. Needed to write. It ends the
    ///   commands of every initiator, so the LUN must not be shared.
    public init(url: Initiator.TargetURL, session: Int = 0, queue: DispatchQueue, endEarlierCommands: Bool,
                onLogin: @escaping (Initiator) throws -> Void = { _ in }) {
        self.url = url
        self.session = session
        self.queue = queue
        self.endEarlierCommands = endEarlierCommands
        self.onLogin = onLogin
    }

    deinit { close() }

    public func login() throws {
        try prepare()
        try activate()
    }

    public func prepare() throws {
        let fresh = try Initiator()
        try fresh.prepareManagedSession(isid: url.sessionID(session), loginTimeout: Self.loginTimeout)
        try fresh.connect(to: url)
        try Self.discardOutputOnClose(fresh.fileDescriptor)
        try onLogin(fresh)
        if endEarlierCommands { try fresh.endEarlierCommands(lun: url.lun) }
        fresh.timeout = 0  // the worker owns the deadlines of its commands
        initiator = fresh
    }

    public var portalGroup: Int { initiator.map { Int(iscsi_get_portal_group($0.context)) } ?? 0 }

    public func activate() throws {
        guard let initiator else { throw ISCSIError.libiscsi("not connected") }
        try attach(initiator.fileDescriptor)
        update()
    }

    public func send(_ command: SCSICommand,
                     completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws {
        guard let initiator else { throw ISCSIError.libiscsi("not connected") }
        // The virtual HBA only has LUN 0 (`VirtualLUN` answers for the others);
        // the remote LUN comes from the URL.
        try initiator.executeAsync(
            lun: url.lun, cdb: command.cdb, direction: command.direction,
            transferLength: command.transferLength,
            dataOut: command.direction == .write ? command.payload[...] : nil,
            completion: completion)
        update()
    }

    @discardableResult public func keepAlive() throws -> Bool {
        guard let initiator else { throw ISCSIError.libiscsi("not connected") }
        let unanswered = try initiator.ping()
        if unanswered > Self.maxUnansweredPings {
            throw ISCSIError.libiscsi("target stopped answering (\(unanswered) pings)")
        }
        update()
        return unanswered > 0
    }

    public var unansweredPings: Int { initiator?.unansweredPings ?? 0 }

    public func close() {
        reader?.cancel()
        reader = nil
        if let writer {
            // A suspended source must be resumed before it is released.
            writer.cancel()
            if !writerActive { writer.resume() }
        }
        writer = nil
        writerActive = false
        if let initiator, initiator.fileDescriptor >= 0 {
            Self.abort(initiator.fileDescriptor)
        }
        // Destroying the context cancels what is pending, through the callbacks.
        initiator = nil
    }

    // MARK: -

    /// Closing the socket, also by the death of this process, throws away what
    /// is still in its send buffer instead of delivering it later.
    static func discardOutputOnClose(_ fd: Int32) throws {
        var option = linger(l_onoff: 1, l_linger: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size)) == 0 else {
            throw ISCSIError.libiscsi("SO_LINGER: \(String(cString: strerror(errno)))")
        }
    }

    /// Resets the connection now, whatever duplicates of the descriptor exist.
    static func abort(_ fd: Int32) {
        if disconnectx(fd, sae_associd_t(SAE_ASSOCID_ANY), sae_connid_t(SAE_CONNID_ANY)) != 0 {
            shutdown(fd, SHUT_RDWR)
        }
    }

    /// Each source watches its own duplicate of the socket, closed only when
    /// the source is done with it: libiscsi closes the original at once, and
    /// the next session could be given the same number.
    private func attach(_ fd: Int32) throws {
        let readFD = dup(fd), writeFD = dup(fd)
        guard readFD >= 0, writeFD >= 0 else {
            if readFD >= 0 { Darwin.close(readFD) }
            throw ISCSIError.libiscsi("dup: \(String(cString: strerror(errno)))")
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        reader.setEventHandler { [weak self] in self?.pump(POLLIN) }
        reader.setCancelHandler { Darwin.close(readFD) }
        reader.resume()
        self.reader = reader
        let writer = DispatchSource.makeWriteSource(fileDescriptor: writeFD, queue: queue)
        writer.setEventHandler { [weak self] in self?.pump(POLLOUT) }
        writer.setCancelHandler { Darwin.close(writeFD) }
        // Created suspended: `update` resumes it only while output is pending.
        self.writer = writer
        writerActive = false
    }

    private func update() {
        guard let initiator, let writer else { return }
        let wanted = initiator.wantedEvents & POLLOUT != 0
        guard wanted != writerActive else { return }
        writerActive = wanted
        if wanted { writer.resume() } else { writer.suspend() }
    }

    private func pump(_ events: Int32) {
        guard let initiator else { return }
        if events == POLLOUT, isOverdue?() == true {
            onFailure?("a command is overdue; its session sends nothing more")
            return
        }
        do {
            try initiator.service(events: events)
            update()
        } catch {
            onFailure?("\(error)")
        }
    }
}
