import Foundation

extension Initiator.RawResult {
    /// The target did not run the command, but will in a while: BUSY, TASK SET
    /// FULL, unit attention, or not ready yet.
    var isPassing: Bool {
        let sense = [UInt8](sense)
        guard status == 2, sense.count > 12 else { return status == 0x08 || status == 0x28 }
        return sense[2] & 0x0F == 6 || sense[2] & 0x0F == 2 && sense[12] == 0x04
    }
}

/// The writes that the target has answered and no flush has covered yet. If the
/// target restarts it may lose them, and only this Mac still has the data.
struct WriteJournal {
    struct Entry {
        var number: Int
        var command: SCSICommand
        var blocks: Range<UInt64>
        /// UNMAP and WRITE SAME have hardly any data, but take memory and time.
        var cost: Int { command.payload.count + 4096 }
    }

    private(set) var entries: [Entry] = []
    private(set) var bytes = 0
    private let limit: Int
    private var next = 0
    /// Flushes on the wire, and the number of the first write each does not cover.
    private var flushes: [UInt64: Int] = [:]
    private var refusedFlushes = 0
    /// Something answered could not be kept safe: the next flush has to say so.
    private var lostWrites = false
    /// The target has no such command, so an answered write is all there is.
    private var noFlush = false

    init(limit: Int) { self.limit = limit }

    var wantsFlush: Bool { bytes >= limit && flushes.isEmpty }
    /// No more commands until a flush makes room: nothing here may be thrown away.
    var isFull: Bool { bytes >= 2 * limit }

    mutating func flushSent(_ command: SCSICommand) {
        // Only one of the whole disk that answers when it is done counts.
        let cdb = [UInt8](command.cdb)
        let blocks = cdb[0] == 0x35 ? cdb.dropFirst(7).prefix(2) : cdb.dropFirst(10).prefix(4)
        guard cdb.count > 1, cdb[1] & 2 == 0, blocks.allSatisfy({ $0 == 0 }) else { return }
        flushes[command.seq] = next
    }

    mutating func answered(_ command: SCSICommand, _ result: Initiator.RawResult) {
        if command.isFlush { return flushed(command, result) }
        guard result.status == 0, !noFlush, let blocks = Self.write(command.cdb) else { return }
        entries.append(Entry(number: next, command: command, blocks: blocks))
        next += 1
        bytes += entries.last!.cost
    }

    private mutating func flushed(_ command: SCSICommand, _ result: Initiator.RawResult) {
        guard let covered = flushes.removeValue(forKey: command.seq) else { return }
        let sense = [UInt8](result.sense)
        if result.status == 0 {
            refusedFlushes = 0
            entries.removeAll { $0.number < covered }
            bytes = entries.reduce(0) { $0 + $1.cost }
        } else if result.status == 2, sense.count > 12, sense[2] & 0x0F == 5, sense[12] == 0x20 {
            noFlush = true
            forget()
        } else if !result.isPassing {
            refusedFlushes += 1
            // A target that cannot flush must not stop the disk for ever.
            if isFull, refusedFlushes >= 6 {
                forget()
                lostWrites = true
            }
        }
    }

    mutating func sessionLost() { flushes.removeAll() }

    /// The target refused to take it again.
    mutating func couldNotRepeat(_ entry: Entry) {
        entries.removeAll { $0.number == entry.number }
        bytes -= entry.cost
        lostWrites = true
    }

    /// True once after such a loss.
    mutating func mustFailFlush() -> Bool {
        defer { lostWrites = false }
        return lostWrites
    }

    private mutating func forget() {
        entries.removeAll()
        bytes = 0
    }

    /// The blocks a command changes. Nil: it is not a write. FUA makes no
    /// difference: left out, an older write would be repeated on top of it.
    static func write(_ cdb: Data) -> Range<UInt64>? {
        let c = [UInt8](cdb)
        func number(_ range: Range<Int>) -> UInt64 { c[range].reduce(0) { $0 << 8 | UInt64($1) } }
        func range(_ lba: Range<Int>, _ count: Range<Int>) -> Range<UInt64> {
            let start = number(lba), (end, overflow) = start.addingReportingOverflow(number(count))
            return start..<(overflow ? .max : end)
        }
        switch c.first {
        case 0x0A where c.count >= 6:
            let start = number(1..<4) & 0x1FFFFF
            return start..<start + (c[4] == 0 ? 256 : UInt64(c[4]))
        case 0x2A where c.count >= 10, 0x2E where c.count >= 10: return range(2..<6, 7..<9)   // and WRITE AND VERIFY
        case 0xAA where c.count >= 12, 0xAE where c.count >= 12: return range(2..<6, 6..<10)
        case 0x8A where c.count >= 16, 0x8E where c.count >= 16: return range(2..<10, 10..<14)
        case 0x41 where c.count >= 10:  // WRITE SAME; 0 blocks: up to the end
            let blocks = range(2..<6, 7..<9)
            return blocks.isEmpty ? blocks.lowerBound..<UInt64.max : blocks
        case 0x93 where c.count >= 16:
            let blocks = range(2..<10, 10..<14)
            return blocks.isEmpty ? blocks.lowerBound..<UInt64.max : blocks
        case 0x42: return 0..<UInt64.max  // UNMAP
        default: return nil
        }
    }
}
