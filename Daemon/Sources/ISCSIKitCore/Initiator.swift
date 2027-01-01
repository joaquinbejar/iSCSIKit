import CLibISCSI
import CryptoKit
import Foundation

public enum ISCSIError: Error, CustomStringConvertible {
    case contextCreationFailed
    case libiscsi(String)
    /// The target asks for a user and password, or refused the ones given.
    case refused

    public var description: String {
        switch self {
        case .contextCreationFailed: return "could not create iscsi context"
        case .libiscsi(let message): return message
        case .refused: return "The target refused the user or password."
        }
    }
}

public struct DiscoveredTarget: Sendable {
    public let name: String
    public let portals: [String]
}

public struct TargetCapacity: Sendable {
    public let blocks: UInt64
    public let blockSize: UInt32

    public var bytes: UInt64 { blocks * UInt64(blockSize) }
}

public struct CHAPCredentials: Sendable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Thin synchronous wrapper over a libiscsi context. One instance per session;
/// not thread-safe, confine each instance to a single thread or actor.
public final class Initiator {
    public static let defaultInitiatorName = "iqn.2026-08.com.taunais.iscsikit:initiator"

    let context: OpaquePointer
    /// Seconds that connecting or one blocking command may take; 0: no limit.
    /// libiscsi's own timeouts are never used: the command it sends on its own
    /// when a login ends can expire, and free, the login it is still processing.
    var timeout: Int32 = 0
    private var waiters: [Waiter] = []

    public init(initiatorName: String = Initiator.defaultInitiatorName) throws {
        guard let ctx = iscsi_create_context(initiatorName) else {
            throw ISCSIError.contextCreationFailed
        }
        self.context = ctx
        // Its own reconnection sends pending writes again.
        iscsi_set_noautoreconnect(ctx, 1)
    }

    deinit {
        iscsi_destroy_context(context)
    }

    private static let noAnswer =
        ISCSIError.libiscsi("The target did not answer in time. Check its address and the network.")

    func lastError() -> ISCSIError {
        Self.explain(iscsi_get_error(context).map { String(cString: $0) } ?? "unknown libiscsi error")
    }

    static func explain(_ text: String) -> ISCSIError {
        // macOS answers this at once when iSCSIKit may not use the local network.
        if [EHOSTUNREACH, ENETUNREACH, ENETDOWN].contains(where: { text.contains("\(String(cString: strerror($0)))(") }) {
            return .libiscsi("This Mac cannot reach the target. Check its address and the network, and that iSCSIKit "
                             + "is on in System Settings > Privacy & Security > Local Network.")
        }
        // When nobody takes the connection, and also when the target closes it at
        // the same time as it refuses the login.
        if text.contains("Operation timed out") { return noAnswer }
        if ["Can not reconnect right now", "while connecting", "POLLHUP", "iscsi_service: socket error"]
            .contains(where: text.contains) {
            return .libiscsi("The target does not accept the connection. Check that it is on, its address and port, "
                             + "and the user and password.")
        }
        if text.contains("timed out") { return noAnswer }
        if text.contains("network interface not available") {
            return .libiscsi("The network interface chosen for this disk is not available.")
        }
        if text.contains("Authentication failure(") || text.contains("Authorization failure(") { return .refused }
        return .libiscsi(text)
    }

    func check(_ result: Int32) throws {
        guard result == 0 else { throw lastError() }
    }

    // MARK: - Blocking calls

    // libiscsi's own `_sync` calls keep their state on the stack. When the
    // connection fails they return with the command still queued, and
    // destroying the context later writes to that stack.

    private final class Waiter {
        var status: Int32?
        let answer: (UnsafeMutableRawPointer?) -> Void
        init(_ answer: @escaping (UnsafeMutableRawPointer?) -> Void) { self.answer = answer }
    }

    /// Starts something that calls back once, and waits for it. `answer` gets
    /// libiscsi's data, valid only during the call.
    func wait(answer: @escaping (UnsafeMutableRawPointer?) -> Void = { _ in },
              _ start: (iscsi_command_cb?, UnsafeMutableRawPointer) -> Int32) throws {
        let waiter = Waiter(answer)
        // Kept until the context is gone: it can call back again then.
        waiters.append(waiter)
        try check(start({ _, status, data, waiter in
            guard let waiter else { return }
            let own = Unmanaged<Waiter>.fromOpaque(waiter).takeUnretainedValue()
            guard own.status == nil else { return }
            own.status = status
            if status == SCSI_STATUS_GOOD.rawValue { own.answer(data) }
        }, Unmanaged.passUnretained(waiter).toOpaque()))
        try serve { waiter.status != nil }
        guard waiter.status == Int32(SCSI_STATUS_GOOD.rawValue) else { throw lastError() }
    }

    private func serve(until done: () -> Bool) throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !done() {
            guard timeout == 0
                    || DispatchTime.now().uptimeNanoseconds - start <= UInt64(timeout) * 1_000_000_000 else {
                throw Self.noAnswer
            }
            var socket = pollfd(fd: fileDescriptor, events: Int16(truncatingIfNeeded: wantedEvents), revents: 0)
            let ready = poll(&socket, 1, 1000)
            guard ready >= 0 || errno == EINTR else {
                throw ISCSIError.libiscsi("poll: \(String(cString: strerror(errno)))")
            }
            let result = iscsi_service(context, ready > 0 ? Int32(socket.revents) : 0)
            guard done() || (result == 0 && fileDescriptor >= 0) else { throw lastError() }
        }
    }

    // MARK: - Discovery

    /// SendTargets discovery against a portal ("host" or "host:port").
    public func discoverTargets(portal: String, chap: CHAPCredentials? = nil) throws -> [DiscoveredTarget] {
        try check(iscsi_set_session_type(context, ISCSI_SESSION_DISCOVERY))
        if let chap { try check(iscsi_set_initiator_username_pwd(context, chap.username, chap.password)) }
        defer { iscsi_disconnect(context) }
        try wait { iscsi_connect_async(context, portal, $0, $1) }
        try wait { iscsi_login_async(context, $0, $1) }

        var targets: [DiscoveredTarget] = []
        try wait(answer: { data in
            var node = data?.assumingMemoryBound(to: iscsi_discovery_address.self)
            while let current = node {
                let name = current.pointee.target_name.map { String(cString: $0) } ?? ""
                var portals: [String] = []
                var portalNode = current.pointee.portals
                while let portal = portalNode {
                    if let text = portal.pointee.portal { portals.append(String(cString: text)) }
                    portalNode = portal.pointee.next
                }
                targets.append(DiscoveredTarget(name: name, portals: portals))
                node = current.pointee.next
            }
        }, { iscsi_discovery_async(context, $0, $1) })
        return targets
    }

    // MARK: - Session

    /// Components of an `iscsi://[user[%pass]@]host[:port]/target-iqn/lun` URL.
    public struct TargetURL: Sendable {
        public let portal: String
        public let target: String
        public let lun: Int32
        public let chap: CHAPCredentials?
        /// Mutual CHAP: credentials the target must prove to us. Populated
        /// from LIBISCSI_CHAP_TARGET_USERNAME / LIBISCSI_CHAP_TARGET_PASSWORD.
        public let targetChap: CHAPCredentials?
        /// BSD name of the only one to use, such as en0. Nil: macOS chooses.
        public var interface: String?

        public init(portal: String, target: String, lun: Int32,
                    chap: CHAPCredentials?, targetChap: CHAPCredentials?, interface: String? = nil) {
            self.interface = interface
            self.portal = portal
            self.target = target
            self.lun = lun
            self.chap = chap
            self.targetChap = targetChap
        }

        public func withMutualCHAP(_ credentials: CHAPCredentials?) -> TargetURL {
            TargetURL(portal: portal, target: target, lun: lun,
                      chap: chap, targetChap: credentials ?? targetChap, interface: interface)
        }

        public func withCHAP(_ credentials: CHAPCredentials) -> TargetURL {
            TargetURL(portal: portal, target: target, lun: lun,
                      chap: credentials, targetChap: targetChap, interface: interface)
        }

        /// The same LUN by another way.
        public func through(_ path: NetworkPath) -> TargetURL {
            TargetURL(portal: path.address, target: target, lun: lun,
                      chap: chap, targetChap: targetChap, interface: path.interface)
        }

        public var description: String { "\(target) lun \(lun) @ \(portal)" + (interface.map { " on \($0)" } ?? "") }
    }

    /// Parses a full iSCSI URL with libiscsi's own parser.
    public func parseURL(_ url: String) throws -> TargetURL {
        guard let parsed = iscsi_parse_full_url(context, url) else {
            // libiscsi quotes the URL in its message, password included, and
            // this one ends up in the log.
            let address = url.lastIndex(of: "@").map { "iscsi://" + url[url.index(after: $0)...] } ?? url
            throw ISCSIError.libiscsi("invalid iSCSI URL \(address): "
                + "expected iscsi://[<user>[%<password>]@]<host>[:<port>]/<target-iqn>/<lun>")
        }
        defer { iscsi_destroy_url(parsed) }
        let value = parsed.pointee
        let portal = withUnsafeBytes(of: value.portal) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let target = withUnsafeBytes(of: value.target) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let user = withUnsafeBytes(of: value.user) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let passwd = withUnsafeBytes(of: value.passwd) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let targetUser = withUnsafeBytes(of: value.target_user) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let targetPasswd = withUnsafeBytes(of: value.target_passwd) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let chap = user.isEmpty ? nil : CHAPCredentials(username: user, password: passwd)
        let targetChap = targetUser.isEmpty ? nil : CHAPCredentials(username: targetUser, password: targetPasswd)
        return TargetURL(portal: portal, target: target, lun: value.lun, chap: chap, targetChap: targetChap)
    }

    /// Full login to a target LUN. After this call succeeds, I/O methods are usable.
    public func connect(portal: String, target: String, lun: Int32,
                        chap: CHAPCredentials? = nil) throws {
        try check(iscsi_set_session_type(context, ISCSI_SESSION_NORMAL))
        try check(iscsi_set_targetname(context, target))
        if let chap {
            try check(iscsi_set_initiator_username_pwd(context, chap.username, chap.password))
        }
        try wait { iscsi_full_connect_async(context, portal, lun, $0, $1) }
    }

    public func connect(to url: TargetURL) throws {
        if let mutual = url.targetChap {
            try check(iscsi_set_target_username_pwd(context, mutual.username, mutual.password))
        }
        if let interface = url.interface {
            _ = interface.withCString { iscsi_set_bind_interfaces(context, UnsafeMutablePointer(mutating: $0)) }
        }
        try connect(portal: url.portal, target: url.target, lun: url.lun, chap: url.chap)
    }

    /// Prepares a session for `SessionWorker`: a fixed ISID, so that logging in
    /// again makes the target drop the previous session and everything it still
    /// had queued. Call before `connect`.
    public func prepareManagedSession(isid: UInt32, loginTimeout: Int32) throws {
        try check(iscsi_set_isid_random(context, isid & 0xFF_FFFF, 0))
        timeout = loginTimeout
    }

    /// Pings the target. Returns how many pings are still unanswered. While
    /// earlier output is still queued a ping would only wait behind it and
    /// count as unanswered by a healthy target; the commands' own deadlines
    /// watch the session then.
    public func ping() throws -> Int {
        guard iscsi_out_queue_length(context) == 0 else { return 0 }
        try check(iscsi_nop_out_async(context, nil, nil, 0, nil))
        return unansweredPings
    }

    public var unansweredPings: Int { Int(iscsi_get_nops_in_flight(context)) }

    /// LOGICAL UNIT RESET: when it is confirmed, no command received before it,
    /// on any session, is left to run. Throws unless it is: a target that will
    /// not confirm it must not be written to.
    public func endEarlierCommands(lun: Int32) throws {
        var response: UInt32 = 0
        do {
            try wait(answer: { response = $0?.loadUnaligned(as: UInt32.self) ?? 0 },
                     { iscsi_task_mgmt_lun_reset_async(context, UInt32(lun), $0, $1) })
            guard response == 0 else { throw ISCSIError.libiscsi("response \(response)") }
        } catch {
            throw ISCSIError.libiscsi("the target did not confirm the end of earlier commands: \(error)")
        }
        // The reset is announced to us too, as a unit attention.
        for _ in 0..<5 {
            let ready = try execute(lun: lun, cdb: Data(count: 6), direction: .none, transferLength: 0)
            guard ready.status == 0x02, ready.sense.count > 2, ready.sense[2] & 0x0F == 0x06 else { return }
        }
    }

    public func disconnect() {
        iscsi_disconnect(context)
    }

    // MARK: - I/O

    /// What a command that only reads answers. Throws unless its status is GOOD.
    func query(lun: Int32, cdb: [UInt8], length: Int) throws -> Data {
        let result = try execute(lun: lun, cdb: Data(cdb), direction: .read, transferLength: UInt32(length))
        guard result.status == 0 else {
            throw ISCSIError.libiscsi("command 0x\(String(cdb[0], radix: 16)): status \(result.status), "
                                      + "sense \(result.sense.map { String(format: "%02x", $0) }.joined())")
        }
        return result.dataIn
    }

    public func readCapacity(lun: Int32) throws -> TargetCapacity {
        let answer = [UInt8](try query(lun: lun, cdb: [0x9E, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 32, 0, 0], length: 32))
        guard answer.count >= 12 else { throw ISCSIError.libiscsi("READ CAPACITY: \(answer.count) bytes") }
        return TargetCapacity(blocks: answer[0..<8].reduce(0) { $0 << 8 | UInt64($1) } &+ 1,
                              blockSize: answer[8..<12].reduce(0) { $0 << 8 | UInt32($1) })
    }

    /// Raw standard INQUIRY data (what the kernel sees through the dext).
    public func inquiryData(lun: Int32) throws -> Data {
        let answer = try query(lun: lun, cdb: [0x12, 0, 0, 0, 255, 0], length: 255)
        guard !answer.isEmpty else { throw ISCSIError.libiscsi("INQUIRY: no data") }
        return answer
    }

    public func inquiry(lun: Int32) throws -> String {
        let answer = [UInt8](try inquiryData(lun: lun))
        func text(_ range: Range<Int>) -> String {
            String(decoding: answer.dropFirst(range.lowerBound).prefix(range.count).prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
        return "\(text(8..<16)) \(text(16..<32))"
    }

    /// Fingerprint of the LUN behind the URL: its address, what it says it is,
    /// and its size. A LUN replaced or resized under the same address gets
    /// another one. Never 0.
    public func identity(of url: TargetURL, capacity: TargetCapacity) throws -> UInt64 {
        var data = Data("\(url.target)\n\(url.lun)\n\(capacity.blocks)\n\(capacity.blockSize)\n".utf8)
        if let page = try vitalProductData(lun: url.lun, page: 0x83) {
            data += try Self.logicalUnitDesignators(page)
        }
        if let page = try vitalProductData(lun: url.lun, page: 0x80) { data += page.dropFirst(4) }
        return SHA256.hash(data: data).prefix(8).reduce(0) { $0 << 8 | UInt64($1) } | 1
    }

    /// nil when the target says it does not have the page. Anything else that is
    /// not the whole page throws: taking it for an answer would give the LUN a
    /// wrong identity.
    private func vitalProductData(lun: Int32, page: UInt8) throws -> Data? {
        var allocation = 255
        while true {
            let cdb = Data([0x12, 1, page, UInt8(allocation >> 8), UInt8(allocation & 0xFF), 0])
            let result = try execute(lun: lun, cdb: cdb, direction: .read,
                                     transferLength: UInt32(allocation))
            if result.status == 0x02, result.sense.count > 2, result.sense[2] & 0x0F == 0x05 { return nil }
            guard result.status == 0 else {
                throw ISCSIError.libiscsi("INQUIRY page 0x\(String(page, radix: 16)): status \(result.status)")
            }
            let length = try Self.vitalProductDataLength(result.dataIn, page: page)
            if result.dataIn.count >= length { return result.dataIn.prefix(length) }
            guard length > allocation, length <= 0xFFFF else {
                throw ISCSIError.libiscsi("INQUIRY page 0x\(String(page, radix: 16)): "
                                          + "\(result.dataIn.count) of \(length) bytes")
            }
            allocation = length
        }
    }

    /// Length of the whole page, header included, as its header states it.
    static func vitalProductDataLength(_ data: Data, page: UInt8) throws -> Int {
        let header = [UInt8](data.prefix(4))
        guard header.count == 4, header[1] == page else {
            throw ISCSIError.libiscsi("INQUIRY page 0x\(String(page, radix: 16)): not that page")
        }
        return 4 + (Int(header[2]) << 8 | Int(header[3]))
    }

    /// The designators of page 0x83 that name the logical unit. The others name
    /// the port, and change with the path.
    static func logicalUnitDesignators(_ page: Data) throws -> Data {
        let bytes = [UInt8](page)
        guard try bytes.count == vitalProductDataLength(page, page: 0x83) else {
            throw ISCSIError.libiscsi("INQUIRY page 0x83 is incomplete")
        }
        var found = Data(), at = 4
        while at < bytes.count {
            guard at + 4 <= bytes.count, at + 4 + Int(bytes[at + 3]) <= bytes.count else {
                throw ISCSIError.libiscsi("INQUIRY page 0x83: a designator is cut short")
            }
            let next = at + 4 + Int(bytes[at + 3])
            if bytes[at + 1] & 0x30 == 0 { found += bytes[at..<next] }
            at = next
        }
        return found
    }

    // MARK: - Raw CDB passthrough

    public enum TransferDirection: Sendable {
        case none, read, write

        var xferDir: Int32 {
            switch self {
            case .none: return Int32(SCSI_XFER_NONE.rawValue)
            case .read: return Int32(SCSI_XFER_READ.rawValue)
            case .write: return Int32(SCSI_XFER_WRITE.rawValue)
            }
        }
    }

    public struct RawResult: Sendable {
        public let status: UInt8
        public let dataIn: Data
        public let sense: Data
        /// Bytes the target reported it did not transfer (underflow residual).
        public let residual: Int

        public init(status: UInt8, dataIn: Data, sense: Data, residual: Int) {
            self.status = status
            self.dataIn = dataIn
            self.sense = sense
            self.residual = residual
        }
    }

    /// Executes an arbitrary CDB against the logged-in session. This is the
    /// data path for the dext: macOS builds the CDBs, we just transport them.
    public func execute(lun: Int32, cdb: Data, direction: TransferDirection,
                        transferLength: UInt32, dataOut: Data.SubSequence? = nil) throws -> RawResult {
        final class Answer { var result: Result<RawResult, Error>? }
        let answer = Answer()
        try executeAsync(lun: lun, cdb: cdb, direction: direction, transferLength: transferLength,
                         dataOut: dataOut) { answer.result = $0 }
        try serve { answer.result != nil }
        return try answer.result!.get()
    }

    /// Turns a finished libiscsi task into a RawResult. A failed transfer
    /// must reach the session worker before it returns status to the driver.
    static func makeResult(task: UnsafeMutablePointer<scsi_task>, status rawStatus: Int32,
                           direction: TransferDirection) throws -> RawResult {
        // libiscsi task status is a full Int32: SCSI status bytes (0x00 GOOD,
        // 0x02 CHECK CONDITION, …) fit a byte, but the transport sentinels
        // CANCELLED/ERROR/TIMEOUT are large values (>= 0x0f000000). Truncating
        // to UInt8 turned CANCELLED into GOOD and TIMEOUT into CHECK CONDITION,
        // hiding failures and defeating the reconnect path. Treat any
        // non-SCSI-status result as a transport error and throw.
        if rawStatus < 0 || rawStatus > 0xFF {
            throw ISCSIError.libiscsi("transport failure: iscsi status 0x\(String(rawStatus, radix: 16))")
        }
        let status = UInt8(rawStatus)

        // READ and WRITE specify an exact number of blocks. An allocation
        // length on e.g. INQUIRY is only an upper bound. Let the usual
        // session recovery handle an incomplete block transfer, including
        // a write whose result is uncertain. Never copy a partial block.
        if status == UInt8(SCSI_STATUS_GOOD.rawValue) {
            switch task.pointee.cdb.0 {
            case 0x08, 0x0a, 0x28, 0x2a, 0xa8, 0xaa, 0x88, 0x8a:
                let expected = task.pointee.expxferlen
                guard task.pointee.residual_status == SCSI_RESIDUAL_NO_RESIDUAL else {
                    throw ISCSIError.libiscsi("GOOD block command with residual \(task.pointee.residual) of \(expected) bytes")
                }
                if direction == .read {
                    let input = task.pointee.datain
                    guard input.size == expected, expected == 0 || input.data != nil else {
                        throw ISCSIError.libiscsi("incomplete block read: \(input.size) of \(expected) bytes")
                    }
                }
            default:
                break
            }
        }

        // On CHECK CONDITION libiscsi stores the raw sense in `datain`; only a
        // GOOD read carries data there.
        var dataIn = Data()
        if direction == .read, status == UInt8(SCSI_STATUS_GOOD.rawValue), task.pointee.datain.size > 0, let base = task.pointee.datain.data {
            dataIn = Data(bytes: base, count: Int(task.pointee.datain.size))
        }

        // libiscsi parses the sense; rebuild a valid fixed-format buffer.
        // Force response code 0x70 (fixed, current) so the host decodes the
        // key at byte 2 and ASC/ASCQ at bytes 12/13 — copying libiscsi's
        // error_type verbatim could stamp a descriptor-format code (0x72),
        // which shifts every field and mangles the sense key.
        var sense = Data()
        if status == UInt8(SCSI_STATUS_CHECK_CONDITION.rawValue) {
            var fixed = [UInt8](repeating: 0, count: 18)
            fixed[0] = 0x70
            fixed[2] = UInt8(truncatingIfNeeded: task.pointee.sense.key.rawValue) & 0x0F
            fixed[7] = 10
            fixed[12] = UInt8(truncatingIfNeeded: task.pointee.sense.ascq >> 8)
            fixed[13] = UInt8(truncatingIfNeeded: task.pointee.sense.ascq & 0xFF)
            sense = Data(fixed)
        }
        return RawResult(status: status, dataIn: dataIn, sense: sense,
                         residual: task.pointee.residual_status == SCSI_RESIDUAL_UNDERFLOW
                             ? Int(task.pointee.residual) : 0)
    }

    // MARK: - Asynchronous execution

    /// The socket libiscsi wants polled. Changes after a reconnect.
    public var fileDescriptor: Int32 { iscsi_get_fd(context) }
    /// POLLIN / POLLOUT mask libiscsi currently wants serviced.
    public var wantedEvents: Int32 { iscsi_which_events(context) }
    /// Commands currently in flight on this session.
    public var inFlight: Int { Int(iscsi_queue_length(context)) }

    /// Drives libiscsi's state machine. Call with the poll events that are
    /// ready, or 0 periodically so it can expire timeouts.
    public func service(events: Int32) throws {
        try check(iscsi_service(context, events))
    }

    /// Everything a queued command must keep alive until libiscsi calls back:
    /// the task, and for writes the payload (libiscsi may send it later, on
    /// R2T, so it cannot live on the caller's stack).
    private final class PendingCommand {
        let task: UnsafeMutablePointer<scsi_task>
        let direction: TransferDirection
        var payload: UnsafeMutablePointer<iscsi_data>?
        var bytes: UnsafeMutablePointer<UInt8>?
        let completion: (Result<RawResult, Error>) -> Void

        init(task: UnsafeMutablePointer<scsi_task>, direction: TransferDirection,
             completion: @escaping (Result<RawResult, Error>) -> Void) {
            self.task = task
            self.direction = direction
            self.completion = completion
        }

        deinit {
            payload?.deinitialize(count: 1)
            payload?.deallocate()
            bytes?.deallocate()
            scsi_free_scsi_task(task)
        }
    }

    /// Queues a CDB without blocking. The completion runs on whichever thread
    /// services this session's socket (see `service(events:)`), i.e. the
    /// caller's event loop; it is invoked exactly once, also for cancelled
    /// or timed-out commands (as a failure).
    public func executeAsync(lun: Int32, cdb: Data, direction: TransferDirection,
                             transferLength: UInt32, dataOut: Data.SubSequence? = nil,
                             completion: @escaping (Result<RawResult, Error>) -> Void) throws {
        var cdbBytes = [UInt8](cdb)
        guard let task = scsi_create_task(Int32(cdbBytes.count), &cdbBytes,
                                          direction.xferDir, Int32(transferLength)) else {
            throw lastError()
        }
        let pending = PendingCommand(task: task, direction: direction, completion: completion)
        if direction == .write, let dataOut, !dataOut.isEmpty {
            let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: dataOut.count)
            _ = dataOut.copyBytes(to: UnsafeMutableBufferPointer(start: bytes, count: dataOut.count))
            let payload = UnsafeMutablePointer<iscsi_data>.allocate(capacity: 1)
            payload.initialize(to: iscsi_data(size: dataOut.count, data: bytes))
            pending.bytes = bytes
            pending.payload = payload
        }

        let callback: iscsi_command_cb = { _, status, _, privateData in
            guard let privateData else { return }
            let pending = Unmanaged<PendingCommand>.fromOpaque(privateData).takeRetainedValue()
            let outcome = Result { try Initiator.makeResult(task: pending.task, status: status,
                                                            direction: pending.direction) }
            pending.completion(outcome)
        }
        let reference = Unmanaged.passRetained(pending).toOpaque()
        let rc = iscsi_scsi_command_async(context, lun, task, callback, pending.payload, reference)
        guard rc == 0 else {
            Unmanaged<PendingCommand>.fromOpaque(reference).release()
            throw lastError()
        }
    }

    public func read(lun: Int32, lba: UInt64, blocks: UInt32, blockSize: UInt32) throws -> Data {
        let cdb = [0x88, 0] + withUnsafeBytes(of: lba.bigEndian, Array.init)
            + withUnsafeBytes(of: blocks.bigEndian, Array.init) + [0, 0]
        return try query(lun: lun, cdb: cdb, length: Int(blocks * blockSize))
    }
}
