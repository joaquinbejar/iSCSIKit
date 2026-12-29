import Foundation

/// The daemon's own record of which driver slot each target has and whether it
/// should be connected when the daemon starts. A disk outlives the daemon under
/// its slot, so the slot must not depend on the order of the target list.
public struct Connections: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var slot: UInt64
        /// False once the user has disconnected it.
        public var wanted: Bool
    }

    /// By `KnownDisks.key`.
    public var targets: [String: Entry] = [:]

    public init() {}

    public func wants(_ key: String) -> Bool { targets[key]?.wanted ?? true }

    /// The slot of `key`, taking one if it has none. `unavailable`: slots in use
    /// by other targets or by disks nobody could remove. Nil: all are taken.
    public mutating func slot(for key: String, of count: UInt64, unavailable: Set<UInt64>) -> UInt64? {
        if let entry = targets[key], !unavailable.contains(entry.slot), entry.slot < count { return entry.slot }
        let recorded = Set(targets.filter { $0.key != key }.values.map(\.slot))
        let free = (0..<count).filter { !unavailable.contains($0) }
        guard let slot = free.first(where: { !recorded.contains($0) }) ?? free.first else { return nil }
        move(key, to: slot)  // whoever had it is not connected, and gets another next time
        return slot
    }

    /// Records where the target already is.
    public mutating func move(_ key: String, to slot: UInt64) {
        for other in targets.keys where other != key && targets[other]?.slot == slot { targets[other] = nil }
        targets[key] = Entry(slot: slot, wanted: wants(key))
    }

    public static func path(besides config: URL) -> URL {
        config.deletingLastPathComponent().appendingPathComponent("connections.json")
    }

    /// Empty when there is no file.
    public static func load(from path: URL) throws -> Connections {
        guard FileManager.default.fileExists(atPath: path.path) else { return Connections() }
        return try JSONDecoder().decode(Connections.self, from: Data(contentsOf: path))
    }

    public func save(to path: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: path, options: .atomic)
    }
}
