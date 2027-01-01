import Foundation

/// A way to a target: another address of the NAS, another interface of this Mac.
public struct NetworkPath: Codable, Equatable, Hashable, Sendable {
    /// host or host:port
    public var address: String
    /// BSD name. Nil: macOS chooses.
    public var interface: String?

    public init(address: String, interface: String? = nil) {
        self.address = address
        self.interface = interface
    }
}

/// How the app talks to the daemon: one JSON line each way over a Unix socket
/// beside the target list, for the same user only. No passwords travel here.
/// The app compiles this file too.
public enum Control {
    public struct Request: Codable, Equatable, Sendable {
        public enum Command: String, Codable, Sendable { case status, connect, disconnect, stop, mount, unmount }
        public var command: Command
        /// `KnownDisks.key` of the target; nil means every one.
        public var target: String?
        /// `Volume.id`, to mount or unmount only that one.
        public var volume: UInt64?

        public init(_ command: Command, target: String? = nil, volume: UInt64? = nil) {
            self.command = command
            self.target = target
            self.volume = volume
        }
    }

    public enum State: String, Codable, Sendable {
        case disconnected, connecting, connected
        /// It was connected and the daemon is logging in again.
        case reconnecting
        case disconnecting, failed
    }

    /// A volume of a connected disk, mounted or not.
    public struct Volume: Codable, Equatable, Identifiable, Sendable {
        /// Of the registry: never reused while the Mac is on, unlike disk4s1.
        public var id: UInt64
        public var name: String
        /// As macOS calls it: apfs, hfs, ntfs, msdos, exfat…
        public var format: String?
        public var mountPoint: String?
        /// Bytes. Nil when macOS does not say.
        public var size: UInt64?
        public var free: UInt64?

        public init(id: UInt64, name: String, format: String? = nil, mountPoint: String? = nil,
                    size: UInt64? = nil, free: UInt64? = nil) {
            (self.id, self.name, self.format) = (id, name, format)
            (self.mountPoint, self.size, self.free) = (mountPoint, size, free)
        }
    }

    public struct Target: Codable, Equatable, Sendable {
        public var key: String
        public var state: State
        /// Why the last attempt to connect or disconnect did not work.
        public var problem: String?
        public var writable = false
        /// BSD name, such as disk4.
        public var disk: String?
        public var volumes: [String] = []
        /// The unmounted ones too. Nil: a daemon before 1.3.0.
        public var allVolumes: [Volume]?
        /// One of them is being mounted or unmounted.
        public var changingVolume: UInt64?
        /// Why the last one could not be.
        public var volumeProblem: String?
        /// Nil while it is not connected.
        public var activity: Activity?
        /// Whether each path works, in the order of the list. Nil with only one.
        public var paths: [Bool]?

        public init(key: String, state: State, problem: String? = nil) {
            self.key = key
            self.state = state
            self.problem = problem
        }
    }

    /// Totals since this daemon took the disk. Two of them give a speed.
    public struct Activity: Codable, Equatable, Sendable {
        public struct Count: Codable, Equatable, Sendable {
            public var commands: UInt64 = 0
            public var bytes: UInt64 = 0
            /// Microseconds from the arrival of each command to its answer, added up.
            public var waited: UInt64 = 0
        }
        public var read = Count()
        public var write = Count()
        /// Commands that ended without an answer from the target.
        public var failures: UInt64 = 0
        /// Times the session was lost and had to be made again.
        public var reconnections: UInt64 = 0
        public var since: Date
        /// When these totals were taken: microseconds of a clock that never goes back.
        public var time: UInt64

        public init(since: Date, time: UInt64) {
            self.since = since
            self.time = time
        }
    }

    /// Between two totals of the same connection.
    public struct Speed: Equatable, Sendable {
        /// Bytes per second.
        public var read: Double
        public var write: Double
        /// Average seconds per command; nil when there was none.
        public var response: Double?

        public init?(from old: Activity, to new: Activity) {
            guard old.since == new.since, new.time > old.time,
                  new.read.bytes >= old.read.bytes, new.write.bytes >= old.write.bytes else { return nil }
            let seconds = Double(new.time - old.time) / 1_000_000
            read = Double(new.read.bytes - old.read.bytes) / seconds
            write = Double(new.write.bytes - old.write.bytes) / seconds
            response = Self.average(commands: new.commands &- old.commands, waited: new.waited &- old.waited)
        }

        static func average(commands: UInt64, waited: UInt64) -> Double? {
            commands == 0 ? nil : Double(waited) / Double(commands) / 1_000_000
        }
    }

    /// Commands answer at once; their result shows up in a later status.
    public struct Reply: Codable, Equatable, Sendable {
        public var pid: Int32
        public var targets: [Target]
        public var error: String?

        public init(pid: Int32 = getpid(), targets: [Target] = [], error: String? = nil) {
            self.pid = pid
            self.targets = targets
            self.error = error
        }
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
        init(_ call: String) { description = "\(call): \(String(cString: strerror(errno)))" }
        init(text: String) { description = text }
    }

    public static func path(besides config: URL) -> URL {
        config.deletingLastPathComponent().appendingPathComponent("control.sock")
    }

    static let maxLine = 256 * 1024

    // MARK: - Client

    /// Blocks up to `timeout` seconds per step. Throws when no daemon is there.
    public static func send(_ request: Request, to path: URL, timeout: Int = 5) throws -> Reply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("socket") }
        defer { close(fd) }
        try prepare(fd, timeout: timeout)
        guard try withAddress(path, { connect(fd, $0, $1) }) == 0 else { throw Failure("connect") }
        try writeLine(request, to: fd)
        return try readLine(Reply.self, from: fd)
    }

    // MARK: - Server

    /// Serves until `stop`. Each connection is handled on its own, so a silent
    /// client holds up nobody.
    public final class Server: Sendable {
        private let source: DispatchSourceRead
        private let path: URL

        public init(at path: URL, handler: @escaping @Sendable (Request) -> Reply) throws {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure("socket") }
            // Left by a daemon that was killed. The driver admits one daemon at
            // a time, so nobody is listening there now.
            unlink(path.path)
            guard try withAddress(path, { bind(fd, $0, $1) }) == 0, chmod(path.path, 0o600) == 0,
                  listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                let failure = Failure("control socket")
                close(fd)
                throw failure
            }
            self.path = path
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                DispatchQueue.global(qos: .userInitiated).async { serve(client, handler) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
        }

        public func stop() {
            source.cancel()
            unlink(path.path)
        }
    }

    private static func serve(_ client: Int32, _ handler: (Request) -> Reply) {
        defer { close(client) }
        var user: uid_t = 0, group: gid_t = 0
        guard getpeereid(client, &user, &group) == 0, user == getuid(),
              fcntl(client, F_SETFL, 0) == 0, (try? prepare(client, timeout: 5)) != nil else { return }
        let reply: Reply
        do { reply = handler(try readLine(Request.self, from: client)) } catch {
            reply = Reply(error: "unknown request")
        }
        try? writeLine(reply, to: client)
    }

    // MARK: - Lines

    private static func prepare(_ fd: Int32, timeout: Int) throws {
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Failure("setsockopt")
        }
    }

    private static func withAddress(_ path: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(text: "the path of the control socket is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func writeLine(_ value: some Encodable, to fd: Int32) throws {
        let line = try JSONEncoder().encode(value) + [0x0A]
        var sent = 0
        while sent < line.count {
            let count = line[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Failure("write") }
            sent += count
        }
    }

    private static func readLine<T: Decodable>(_ type: T.Type, from fd: Int32) throws -> T {
        var line = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while line.last != 0x0A {
            guard line.count < maxLine else { throw Failure(text: "the message is too long") }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw count == 0 ? Failure(text: "the connection was closed") : Failure("read") }
            line += buffer[..<count]
        }
        return try JSONDecoder().decode(type, from: line)
    }
}

extension Control.Activity {
    public var commands: UInt64 { read.commands + write.commands }
    public var waited: UInt64 { read.waited + write.waited }
    /// Average seconds per command since the disk was connected.
    public var response: Double? { Control.Speed.average(commands: commands, waited: waited) }
}
