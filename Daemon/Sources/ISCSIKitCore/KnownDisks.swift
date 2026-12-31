import Foundation

/// Remembers which disk was behind each LUN address, so that a LUN recreated
/// or swapped on the NAS is not written to as if it were the old one. The
/// daemon records, the app confirms. The app compiles this file too.
public struct KnownDisks: Codable, Equatable, Sendable {
    public struct Disk: Codable, Equatable, Sendable {
        /// `Initiator.identity`: serial, designators and size.
        public var identity: UInt64
        /// Another disk answered at this address, and nobody has confirmed it.
        public var replacement: UInt64?
        /// Bytes of each one, for the user to compare. Nil if it was recorded
        /// before 1.1.0.
        public var size: UInt64?
        public var replacementSize: UInt64?
    }

    public var disks: [String: Disk] = [:]

    public init() {}

    /// Independent of portal, credentials and name.
    public static func key(target: String, lun: Int32) -> String { "\(target)/\(lun)" }

    /// The key of `iscsi://[login@]host[:port]/iqn/lun`.
    public static func key(url: String) -> String? {
        let parts = url[(url.lastIndex(of: "@").map(url.index(after:)) ?? url.startIndex)...]
            .replacingOccurrences(of: "iscsi://", with: "").split(separator: "/")
        guard parts.count == 3, let lun = Int32(parts[2].prefix { $0 != "?" }) else { return nil }
        return key(target: String(parts[1]), lun: lun)
    }

    /// True: the same disk as before, or the first one seen there.
    public mutating func recognize(_ identity: UInt64, size: UInt64? = nil, at key: String) -> Bool {
        var disk = disks[key] ?? Disk(identity: identity)
        defer { disks[key] = disk }
        guard disk.identity == identity else {
            (disk.replacement, disk.replacementSize) = (identity, size)
            return false
        }
        (disk.replacement, disk.replacementSize) = (nil, nil)
        disk.size = size ?? disk.size
        return true
    }

    public mutating func confirmReplacement(at key: String) {
        guard let disk = disks[key], let new = disk.replacement else { return }
        disks[key] = Disk(identity: new, size: disk.replacementSize)
    }

    public static func path(besides config: URL) -> URL {
        config.deletingLastPathComponent().appendingPathComponent("disks.json")
    }

    /// Empty when there is no file. Throws if there is one that cannot be read:
    /// taking it for empty would accept any disk.
    public static func load(from path: URL) throws -> KnownDisks {
        guard FileManager.default.fileExists(atPath: path.path) else { return KnownDisks() }
        return try JSONDecoder().decode(KnownDisks.self, from: Data(contentsOf: path))
    }

    public func save(to path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: path, options: .atomic)
    }
}
