import Foundation
import IOKit

/// The disk macOS made of one of our targets.
enum MountedDisk {
    /// BSD name ("disk4") of the target's disk, or nil when it has none.
    static func name(targetID: UInt64) -> String? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOSCSIParallelInterfaceDevice"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(device, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            guard property(parent, "IOUserClass") as? String == "iSCSIKitDext",
                  let protocolInfo = property(device, "Protocol Characteristics") as? [String: Any],
                  (protocolInfo["SCSI Target Identifier"] as? NSNumber)?.uint64Value == targetID
            else { continue }
            return IORegistryEntrySearchCFProperty(
                device, kIOServicePlane, "BSD Name" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively)) as? String
        }
        return nil
    }

    /// Unmounts every volume of the disk, APFS ones included. Returns why it
    /// could not, or nil.
    static func unmount(_ disk: String) -> String? { diskutil("unmountDisk", disk) }

    static func mount(_ disk: String) -> String? { diskutil("mountDisk", disk) }

    private static func diskutil(_ verb: String, _ disk: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = [verb, disk]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return "\(error)" }
        guard done.wait(timeout: .now() + 60) == .success else {
            process.terminate()
            return "diskutil did not finish"
        }
        guard process.terminationStatus != 0 else { return nil }
        return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
