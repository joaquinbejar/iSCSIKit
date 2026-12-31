import Foundation

/// Coordinates a shutdown across all disks. The registry and diskutil live
/// in the daemon. The time budget and rollback policy are testable here.
public enum VolumeShutdown {
    public struct Media: Equatable {
        public let target: UInt64
        public let disk: String
        public let name: String
        public let id: UInt64
        public let mountPoint: String?
        public let readOnly: Bool
        public let openLeaf: Bool

        public init(target: UInt64 = 0, disk: String, name: String, id: UInt64, mountPoint: String? = nil,
                    readOnly: Bool = false, openLeaf: Bool = false) {
            self.target = target
            self.disk = disk
            self.name = name
            self.id = id
            self.mountPoint = mountPoint
            self.readOnly = readOnly
            self.openLeaf = openLeaf
        }
    }

    /// Returns nil only when removal can proceed. Keep time for the driver's
    /// removal wait (35 s), closing sessions and flushing the final trace.
    /// `unreachable` says why one of these targets cannot be written to now.
    public static func prepare(
        snapshot: () throws -> [Media],
        unreachable: (Set<UInt64>) -> String? = { _ in nil },
        unmount: (String, TimeInterval) -> String?,
        restore: (Media, TimeInterval) -> String?,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> String? {
        let deadline = now() + 90
        var attempted = [Media]()
        var failures = [String]()
        do {
            let initial = try snapshot()
            let mounted = initial.filter { $0.mountPoint != nil }
            if let busy = initial.first(where: { $0.openLeaf && $0.mountPoint == nil }) {
                return "\(busy.name) is in use"
            }
            // An unmount cannot be taken back: macOS would complete it when
            // the target returns, long after we refused to stop.
            if !mounted.isEmpty, let reason = unreachable(Set(mounted.map(\.target))) {
                return reason
            }
            for disk in Set(mounted.map(\.disk)).sorted() {
                let volumes = mounted.filter { $0.disk == disk }
                // unmountDisk affects even a volume that was mounted between
                // snapshots. Refuse a changed set before touching this disk.
                let current = try snapshot().filter {
                    $0.disk == disk && ($0.mountPoint != nil || $0.openLeaf)
                }
                guard current.count == volumes.count, volumes.allSatisfy(current.contains) else {
                    failures.append("\(disk) changed before unmount")
                    break
                }
                let remaining = min(60, deadline - now())
                guard remaining > 0 else {
                    failures.append("unmount deadline reached")
                    break
                }
                attempted += volumes
                var problem = unmount(disk, remaining)
                // Spotlight or a slow target keep a volume busy for a moment.
                for _ in 0..<3 where problem != nil && deadline - now() > 10 {
                    pause(2)
                    let present = try snapshot().filter { $0.disk == disk }
                    let left = present.filter { $0.mountPoint != nil || $0.openLeaf }
                    guard left.allSatisfy(volumes.contains),
                          volumes.allSatisfy({ old in present.contains { $0.id == old.id } }) else { break }
                    problem = left.isEmpty ? nil : unmount(disk, min(60, deadline - now()))
                }
                if let reason = problem {
                    failures.append("\(disk) could not be unmounted: \(reason)")
                    break
                }
            }
            if failures.isEmpty {
                if let busy = try snapshot().first(where: { $0.mountPoint != nil || $0.openLeaf }) {
                    failures.append("\(busy.name) is still in use")
                } else {
                    return nil
                }
            }
        } catch {
            failures.append("cannot verify mounted volumes: \(error)")
        }

        // A whole-disk unmount may succeed for only some volumes. Never
        // mount a previously unmounted volume, or a reused BSD device name.
        let rollbackDeadline = now() + 20
        for volume in attempted.reversed() {
            do {
                guard let current = try snapshot().first(where: {
                    $0.id == volume.id && $0.name == volume.name && $0.disk == volume.disk
                }) else {
                    failures.append("\(volume.name) changed, skipping remount")
                    continue
                }
                guard current.mountPoint == nil else { continue }
                guard !current.openLeaf else {
                    failures.append("\(volume.name) is in use, skipping remount")
                    continue
                }
                let remaining = rollbackDeadline - now()
                guard remaining > 0 else {
                    failures.append("remount deadline reached")
                    break
                }
                if let reason = restore(volume, remaining) {
                    failures.append("\(volume.name) stays unmounted: \(reason)")
                }
            } catch {
                failures.append("cannot verify \(volume.name) before remount: \(error)")
            }
        }
        return failures.joined(separator: ". ")
    }
}
