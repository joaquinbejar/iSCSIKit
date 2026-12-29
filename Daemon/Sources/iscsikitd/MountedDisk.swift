import Foundation
import IOKit
import ISCSIKitCore

/// The disk macOS made of one of our targets.
enum MountedDisk {
    /// MNT_NOWAIT avoids sending a filesystem query down a disconnected path.
    private static func mounts() throws -> [String: (point: String, readOnly: Bool)] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { throw ISCSIError.libiscsi("cannot read the mount table") }
        defer { free(buffer) }
        var result: [String: (String, Bool)] = [:]
        for mount in UnsafeBufferPointer(start: buffer, count: Int(count)) {
            let source = withUnsafeBytes(of: mount.f_mntfromname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard source.hasPrefix("/dev/disk") else { continue }
            let path = withUnsafeBytes(of: mount.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            result[String(source.dropFirst(5))] = (path, mount.f_flags & UInt32(MNT_RDONLY) != 0)
        }
        return result
    }

    /// APFS volumes have their own synthesized BSD names. Follow the registry
    /// below the specific SCSI device rather than comparing disk number prefixes.
    static func snapshot(targets: Set<UInt64>) throws -> [VolumeShutdown.Media] {
        let mounted = try mounts()
        var result: [VolumeShutdown.Media] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOSCSIParallelInterfaceDevice"),
                                           &iterator) == KERN_SUCCESS else {
            throw ISCSIError.libiscsi("cannot enumerate SCSI devices")
        }
        // No SCSI device at all: there is no iterator, and 0 is not a valid one.
        guard iterator != 0 else { return result }
        defer { IOObjectRelease(iterator) }
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(device, kIOServicePlane, &parent) == KERN_SUCCESS else {
                throw ISCSIError.libiscsi("SCSI device disappeared")
            }
            defer { IOObjectRelease(parent) }
            guard property(parent, "IOUserClass") as? String == "iSCSIKitDext" else { continue }
            guard let protocolInfo = property(device, "Protocol Characteristics") as? [String: Any],
                  let id = (protocolInfo["SCSI Target Identifier"] as? NSNumber)?.uint64Value else {
                throw ISCSIError.libiscsi("missing SCSI target identifier")
            }
            guard targets.contains(id) else { continue }
            var children: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(device, kIOServicePlane,
                                                IOOptionBits(kIORegistryIterateRecursively),
                                                &children) == KERN_SUCCESS else {
                throw ISCSIError.libiscsi("cannot enumerate target media")
            }
            defer { IOObjectRelease(children) }
            var disk: String?
            while case let entry = IOIteratorNext(children), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard IOObjectConformsTo(entry, "IOMedia") != 0 else { continue }
                var registryID: UInt64 = 0
                guard let name = property(entry, "BSD Name") as? String,
                      IORegistryEntryGetRegistryEntryID(entry, &registryID) == KERN_SUCCESS else {
                    throw ISCSIError.libiscsi("incomplete media identity")
                }
                if disk == nil, property(entry, "Whole") as? Bool == true { disk = name }
                guard let disk else { throw ISCSIError.libiscsi("missing physical disk") }
                let openLeaf = property(entry, "Leaf") as? Bool == true &&
                               property(entry, "Open") as? Bool == true
                result.append(.init(target: id, disk: disk, name: name, id: registryID,
                                    mountPoint: mounted[name]?.point,
                                    readOnly: mounted[name]?.readOnly ?? false, openLeaf: openLeaf))
            }
            guard IOIteratorIsValid(children) != 0 else {
                throw ISCSIError.libiscsi("media changed during enumeration")
            }
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            throw ISCSIError.libiscsi("SCSI devices changed during enumeration")
        }
        return result
    }

    /// Any device that comes or goes meanwhile spoils an enumeration.
    private static func settledSnapshot(targets: Set<UInt64>) throws -> [VolumeShutdown.Media] {
        for _ in 0..<20 {
            if let result = try? snapshot(targets: targets) { return result }
            usleep(150_000)
        }
        return try snapshot(targets: targets)
    }

    static func prepare(targets: Set<UInt64>, unreachable: (Set<UInt64>) -> String?) -> String? {
        VolumeShutdown.prepare(snapshot: { try settledSnapshot(targets: targets) },
                               unreachable: unreachable,
                               unmount: { diskutil(["unmountDisk", $0], timeout: $1) },
                               restore: { volume, timeout in
            var args = ["mount"]
            if volume.readOnly { args.append("readOnly") }
            if let point = volume.mountPoint, !point.hasPrefix("/Volumes/") {
                args += ["-mountPoint", point]
            }
            return diskutil(args + [volume.name], timeout: timeout)
        })
    }

    private static func diskutil(_ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        // A pipe that nobody drains while waiting can block the child.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return "\(error)" }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return "diskutil did not finish"
        }
        return process.terminationStatus == 0 ? nil : "diskutil exited with status \(process.terminationStatus)"
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
