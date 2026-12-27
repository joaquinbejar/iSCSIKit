import CISCSIKitShared
import Foundation

/// Append-only task trace in ~/Library/Logs/iSCSIKit. Without `full` only what
/// went wrong is written: every step of every task is tens of MB per second at
/// full speed. scripts/check-trace.py needs a full one. Fsynced on every flush
/// so the evidence survives a watchdog panic and reboot. Lines are
/// `t=<uptime ns> src=<dext|daemon> ev=<name> seq=<n> task=<id> ...`; seq is
/// the dext's per-task sequence number (task IDs and slots are reused).
/// Events may come from any thread; only `flush` touches the disk. Events past
/// `capacity` between two flushes are dropped and counted, never waited for.
final class TraceLog: @unchecked Sendable {
    private static let capacity = 400_000
    private let lock = NSLock()
    private var dropped = 0
    private let handle: FileHandle?
    let path: String
    private var pending: [String] = []
    private let full: Bool
    private static let routine: Set<UInt32> = [
        kISCSIKitEvReceived.rawValue, kISCSIKitEvSlotReserved.rawValue, kISCSIKitEvNotifyOK.rawValue,
        kISCSIKitEvDequeueOK.rawValue, kISCSIKitEvResponse.rawValue, kISCSIKitEvCompleted.rawValue,
    ]

    init(full: Bool, directory: URL? = nil, date: Date = Date()) {
        self.full = full
        // Elsewhere when the boot disk itself is part of what is being tested.
        let dir = directory
            ?? ProcessInfo.processInfo.environment["ISCSIKIT_TRACE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/iSCSIKit")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: date)
            .replacingOccurrences(of: ":", with: "")
        // A restart after a kill can be less than a second away. Retain the
        // earlier process's trace even if the wall clock has not advanced.
        let suffix = String(format: "%020llu", Self.now())
        let url = dir.appendingPathComponent("trace-\(stamp)-\(suffix).log")
        path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        handle = fd == -1 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if handle == nil {
            logError("trace log unavailable at \(url.path)")
        }
    }

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// A step every task goes through.
    func routine(_ event: String, seq: UInt64, task: UInt64, _ detail: @autoclosure () -> String = "") {
        if full { daemon(event, seq: seq, task: task, detail()) }
    }

    func daemon(_ event: String, seq: UInt64, task: UInt64, _ detail: String = "") {
        append("t=\(Self.now()) src=daemon ev=\(event) seq=\(seq) task=\(task)"
                       + (detail.isEmpty ? "" : " " + Self.singleLine(detail)))
    }

    func note(_ text: String) {
        append("t=\(Self.now()) src=daemon ev=Note \(Self.singleLine(text))")
    }

    // libiscsi can put a newline in the middle of a login diagnostic.
    private static func singleLine(_ text: String) -> String {
        guard text.utf8.contains(10) || text.utf8.contains(13) else { return text }
        return text.replacingOccurrences(of: "\r", with: "\\r", options: .literal)
                   .replacingOccurrences(of: "\n", with: "\\n", options: .literal)
    }

    func dext(_ e: ISCSIKitEvent) {
        guard full || !Self.routine.contains(UInt32(e.type)) else { return }
        let name = Self.eventName(e.type)
        let code = String(UInt32(e.code), radix: 16)
        append("t=\(e.timeNs) src=dext ev=\(name) seq=\(e.seq) task=\(e.taskID) code=0x\(code) value=\(e.value) extra=\(e.extra)")
    }

    private func append(_ line: String) {
        lock.withLock {
            if pending.count < Self.capacity { pending.append(line) } else { dropped += 1 }
        }
    }

    /// Writes everything buffered and fsyncs. One caller at a time.
    func flush() {
        var (lines, lost) = lock.withLock {
            defer { pending.removeAll(keepingCapacity: true); dropped = 0 }
            return (pending, dropped)
        }
        if lost > 0 { lines.append("t=\(Self.now()) src=daemon ev=Note trace buffer overwrote \(lost) events") }
        guard !lines.isEmpty, let handle else { return }
        do {
            try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
            if fsync(handle.fileDescriptor) != 0 { logError("trace: fsync failed (errno \(errno))") }
        } catch {
            logError("trace: \(error)")
        }
    }

    static func eventName(_ type: UInt8) -> String {
        switch UInt32(type) {
        case kISCSIKitEvReceived.rawValue: return "Received"
        case kISCSIKitEvBufferFailed.rawValue: return "BufferFailed"
        case kISCSIKitEvNoClient.rawValue: return "NoClient"
        case kISCSIKitEvSlotReserved.rawValue: return "SlotReserved"
        case kISCSIKitEvNoSlot.rawValue: return "NoSlot"
        case kISCSIKitEvNotifyOK.rawValue: return "NotifyOK"
        case kISCSIKitEvNotifyNoCallback.rawValue: return "NotifyNoCallback"
        case kISCSIKitEvDequeueOK.rawValue: return "DequeueOK"
        case kISCSIKitEvDequeueFailed.rawValue: return "DequeueFailed"
        case kISCSIKitEvDequeueNotFound.rawValue: return "DequeueNotFound"
        case kISCSIKitEvResponse.rawValue: return "Response"
        case kISCSIKitEvResponseNotFound.rawValue: return "ResponseNotFound"
        case kISCSIKitEvCompleted.rawValue: return "Completed"
        case kISCSIKitEvDisconnectFailed.rawValue: return "DisconnectFailed"
        case kISCSIKitEvDeadlineExpired.rawValue: return "DeadlineExpired"
        case kISCSIKitEvClientFenced.rawValue: return "ClientFenced"
        case kISCSIKitEvDeadlineLatched.rawValue: return "DeadlineLatched"
        case kISCSIKitEvTimerFailed.rawValue: return "TimerFailed"
        case kISCSIKitEvTargetRefused.rawValue: return "TargetRefused"
        case kISCSIKitEvTaskManagement.rawValue: return "TaskManagement"
        case kISCSIKitEvTargetStuck.rawValue: return "TargetStuck"
        default: return "Unknown\(type)"
        }
    }
}
