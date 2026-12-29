import CISCSIKitShared
import Foundation
import IOKit

enum DextClientError: Error, CustomStringConvertible {
    case serviceNotFound
    case wrongVersion(kern_return_t)
    case ioKit(String, kern_return_t)

    var description: String {
        switch self {
        case .serviceNotFound:
            return "iSCSIKitDext service not found — is the driver extension installed and approved?"
        case .wrongVersion(let code):
            return "the active driver does not match this version of iSCSIKit; update or approve it in "
                + "System Settings (0x\(String(UInt32(bitPattern: code), radix: 16)))"
        case .ioKit(let call, let code):
            return "\(call) failed: 0x\(String(UInt32(bitPattern: code), radix: 16))"
        }
    }
}

extension Error {
    /// The kern_return of a failed dext call.
    var dextCode: UInt32 {
        guard case .ioKit(_, let code)? = self as? DextClientError else {
            return UInt32(bitPattern: KERN_FAILURE)
        }
        return UInt32(bitPattern: code)
    }
}

/// What the daemon needs from the driver. The tests have another one.
protocol TargetDriver: AnyObject {
    var onTaskPending: ((_ taskID: UInt64, _ seq: UInt64) -> Void)? { get set }
    func registerCallback() throws
    func claimTarget(_ targetID: UInt64, identity: UInt64) throws -> Bool
    func registerTarget(_ targetID: UInt64) throws
    func unregisterTarget(_ targetID: UInt64) throws
    func stats() throws -> ISCSIKitStats
    func dequeueTask(_ taskID: UInt64, seq: UInt64) throws -> (ISCSIKitTaskDescriptor, Data?)
    func listPending(minAgeMs: UInt64) throws -> [(taskID: UInt64, ageMs: UInt64, seq: UInt64)]
    func readEvents(from index: UInt64) throws -> (events: [ISCSIKitEvent], next: UInt64, lost: UInt64)
    func completeTask(_ response: ISCSIKitTaskResponse, dataIn: Data) throws
}

/// IOKit connection to the dext's user client. Calls may come from any thread;
/// the async "task pending" callback fires on `queue`.
final class DextClient: TargetDriver, @unchecked Sendable {
    private var connection: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private let queue: DispatchQueue
    private(set) var epoch: UInt64 = 0
    var onTaskPending: ((_ taskID: UInt64, _ seq: UInt64) -> Void)?

    /// `anyVersion` skips the version check; only `retire` works then.
    init(queue: DispatchQueue, anyVersion: Bool = false) throws {
        self.queue = queue
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceNameMatching(ISCSIKIT_SERVICE_NAME)
        )
        guard service != 0 else { throw DextClientError.serviceNotFound }
        defer { IOObjectRelease(service) }

        let ret = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("IOServiceOpen", ret) }
        // Build 39 wants a Hello before Retire, so it is always sent.
        do { try hello() } catch { if !anyVersion { throw error } }
    }

    private func hello() throws {
        var input = [UInt64(ISCSIKIT_PROTOCOL_VERSION)]
        var output: [UInt64] = [0, 0]
        var count: UInt32 = 2
        let ret = IOConnectCallScalarMethod(
            connection, UInt32(kISCSIKitMethodHello.rawValue), &input, 1, &output, &count
        )
        // A driver older than Hello does not know the method at all.
        guard ret == KERN_SUCCESS else { throw DextClientError.wrongVersion(ret) }
        epoch = output[1]
    }

    deinit {
        if let notifyPort { IONotificationPortDestroy(notifyPort) }
        if connection != 0 { IOServiceClose(connection) }
    }

    func registerCallback() throws {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw DextClientError.ioKit("IONotificationPortCreate", KERN_FAILURE)
        }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, queue)

        // IODispatchCalloutFromMessage invokes the callout with the async
        // arguments unpacked: (refcon, result, arg0, arg1, …), not as an
        // array. arg0 is the controller task id, arg1 the dext's seq.
        let callback: IOAsyncCallback2 = { refcon, result, arg0, arg1 in
            guard result == KERN_SUCCESS, let refcon else { return }
            let client = Unmanaged<DextClient>.fromOpaque(refcon).takeUnretainedValue()
            let taskID = UInt64(UInt(bitPattern: arg0))
            let seq = UInt64(UInt(bitPattern: arg1))
            client.onTaskPending?(taskID, seq)
        }

        var asyncRef = [UInt64](repeating: 0, count: Int(kIOAsyncCalloutCount))
        asyncRef[Int(kIOAsyncCalloutFuncIndex)] = UInt64(UInt(bitPattern: unsafeBitCast(callback, to: Int.self)))
        asyncRef[Int(kIOAsyncCalloutRefconIndex)] = UInt64(UInt(bitPattern: Int(bitPattern: Unmanaged.passUnretained(self).toOpaque())))

        var outputCount: UInt32 = 0
        let ret = IOConnectCallAsyncScalarMethod(
            connection,
            UInt32(kISCSIKitMethodRegisterCallback.rawValue),
            IONotificationPortGetMachPort(notifyPort),
            &asyncRef,
            UInt32(kIOAsyncCalloutCount),
            nil, 0,
            nil, &outputCount
        )
        guard ret == KERN_SUCCESS else {
            throw DextClientError.ioKit("RegisterCallback", ret)
        }
    }

    func retire() throws {
        let ret = IOConnectCallScalarMethod(
            connection, UInt32(kISCSIKitMethodRetire.rawValue), nil, 0, nil, nil
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("Retire", ret) }
    }

    /// See kISCSIKitMethodClaimTarget. False: the id belongs to another LUN.
    func claimTarget(_ targetID: UInt64, identity: UInt64) throws -> Bool {
        var input = [targetID, identity]
        let ret = IOConnectCallScalarMethod(
            connection, UInt32(kISCSIKitMethodClaimTarget.rawValue), &input, 2, nil, nil
        )
        if ret == KERN_SUCCESS { return true }
        // kIOReturnExclusiveAccess, kIOReturnBusy
        if [0xE000_02C5, 0xE000_02D5].contains(UInt32(bitPattern: ret)) { return false }
        throw DextClientError.ioKit("ClaimTarget", ret)
    }

    func stats() throws -> ISCSIKitStats {
        var stats = ISCSIKitStats()
        var length = MemoryLayout<ISCSIKitStats>.size
        let ret = IOConnectCallStructMethod(
            connection, UInt32(kISCSIKitMethodStats.rawValue), nil, 0, &stats, &length
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("Stats", ret) }
        return stats
    }

    func registerTarget(_ targetID: UInt64) throws {
        var input = [targetID]
        let ret = IOConnectCallScalarMethod(
            connection, UInt32(kISCSIKitMethodRegisterTarget.rawValue),
            &input, 1, nil, nil
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("RegisterTarget", ret) }
    }

    func unregisterTarget(_ targetID: UInt64) throws {
        var input = [targetID]
        let ret = IOConnectCallScalarMethod(
            connection, UInt32(kISCSIKitMethodUnregisterTarget.rawValue),
            &input, 1, nil, nil
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("UnregisterTarget", ret) }
    }

    /// Returns descriptor plus dataOut payload for writes. No payload (nil) means
    /// it did not arrive whole: the task is ours and has to be failed.
    func dequeueTask(_ taskID: UInt64, seq: UInt64) throws -> (ISCSIKitTaskDescriptor, Data?) {
        var input = [taskID, seq]
        let capacity = MemoryLayout<ISCSIKitTaskDescriptor>.size + Int(ISCSIKIT_MAX_TRANSFER)
        var buffer = [UInt8](repeating: 0, count: capacity)
        var length = capacity

        let ret = IOConnectCallMethod(
            connection, UInt32(kISCSIKitMethodDequeueTask.rawValue),
            &input, 2,
            nil, 0,
            nil, nil,
            &buffer, &length
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("DequeueTask", ret) }
        guard length >= MemoryLayout<ISCSIKitTaskDescriptor>.size else {
            throw DextClientError.ioKit("DequeueTask short read", KERN_FAILURE)
        }

        let descriptor = buffer.withUnsafeBytes {
            $0.load(as: ISCSIKitTaskDescriptor.self)
        }
        // For large outputs IOKit reports the size of our buffer, not what the
        // dext wrote, so the length comes from the descriptor.
        guard UInt32(descriptor.direction) == kISCSIKitWrite.rawValue else { return (descriptor, Data()) }
        let start = MemoryLayout<ISCSIKitTaskDescriptor>.size
        let end = start + Int(descriptor.transferLength)
        guard end <= length else { return (descriptor, nil) }
        let payload = Data(buffer[start..<end])
        return (descriptor, payload)
    }

    /// Tasks queued in the dext but never dequeued for at least `minAgeMs`:
    /// their "task pending" notification never reached us.
    func listPending(minAgeMs: UInt64) throws -> [(taskID: UInt64, ageMs: UInt64, seq: UInt64)] {
        var input = [minAgeMs]
        // Mirrors ISCSIKIT_LIST_PENDING_BYTES (a computed macro Swift cannot import).
        let words = 1 + 3 * Int(ISCSIKIT_MAX_TASKS)
        var buffer = [UInt64](repeating: 0, count: words)
        var length = words * MemoryLayout<UInt64>.size
        let ret = IOConnectCallMethod(
            connection, UInt32(kISCSIKitMethodListPending.rawValue),
            &input, 1,
            nil, 0,
            nil, nil,
            &buffer, &length
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("ListPending", ret) }
        let count = min(Int(buffer[0]), Int(ISCSIKIT_MAX_TASKS))
        var result: [(taskID: UInt64, ageMs: UInt64, seq: UInt64)] = []
        for index in 0..<count {
            let taskID: UInt64 = buffer[1 + 3 * index]
            let ageMs: UInt64 = buffer[2 + 3 * index]
            let seq: UInt64 = buffer[3 + 3 * index]
            result.append((taskID: taskID, ageMs: ageMs, seq: seq))
        }
        return result
    }

    /// Reads up to ISCSIKIT_EVENT_BATCH trace events starting at `index`.
    /// `lost` counts events the ring overwrote before they were read.
    func readEvents(from index: UInt64) throws
        -> (events: [ISCSIKitEvent], next: UInt64, lost: UInt64) {
        var input = [index]
        let headerSize = MemoryLayout<ISCSIKitEventBatchHeader>.size
        let eventSize = MemoryLayout<ISCSIKitEvent>.stride
        let capacity = headerSize + eventSize * Int(ISCSIKIT_EVENT_BATCH)
        var buffer = [UInt8](repeating: 0, count: capacity)
        var length = capacity
        let ret = IOConnectCallMethod(
            connection, UInt32(kISCSIKitMethodReadEvents.rawValue),
            &input, 1,
            nil, 0,
            nil, nil,
            &buffer, &length
        )
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("ReadEvents", ret) }
        return buffer.withUnsafeBytes { raw in
            let header = raw.loadUnaligned(as: ISCSIKitEventBatchHeader.self)
            let count = min(Int(header.count), Int(ISCSIKIT_EVENT_BATCH))
            var events: [ISCSIKitEvent] = []
            events.reserveCapacity(count)
            for i in 0..<count {
                events.append(raw.loadUnaligned(fromByteOffset: headerSize + i * eventSize,
                                                as: ISCSIKitEvent.self))
            }
            let lost = header.firstIndex > index ? header.firstIndex - index : 0
            return (events, header.nextIndex, lost)
        }
    }

    func completeTask(_ response: ISCSIKitTaskResponse, dataIn: Data) throws {
        var response = response
        var packet = Data(bytes: &response, count: MemoryLayout<ISCSIKitTaskResponse>.size)
        packet.append(dataIn)
        let ret = packet.withUnsafeBytes { bytes in
            IOConnectCallStructMethod(
                connection, UInt32(kISCSIKitMethodCompleteTask.rawValue),
                bytes.baseAddress, bytes.count,
                nil, nil
            )
        }
        guard ret == KERN_SUCCESS else { throw DextClientError.ioKit("CompleteTask", ret) }
    }
}
