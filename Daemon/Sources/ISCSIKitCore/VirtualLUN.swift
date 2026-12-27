import Foundation

/// Every disk is LUN 0 of its own virtual target, whatever its number on the
/// real one. The kernel must not learn of the target's other LUNs: their
/// commands would all reach the one in the URL, and the same blocks would show
/// up as several disks.
public enum VirtualLUN {
    /// The answer to a command that must not reach the target, or nil.
    public static func answer(lun: UInt64, cdb: Data, transferLength: UInt32) -> Initiator.RawResult? {
        let cdb = [UInt8](cdb)
        if lun != 0 {
            // ILLEGAL REQUEST, LOGICAL UNIT NOT SUPPORTED
            var sense = [UInt8](repeating: 0, count: 18)
            sense[0] = 0x70
            sense[2] = 0x05
            sense[7] = 10
            sense[12] = 0x25
            return Initiator.RawResult(status: 0x02, dataIn: Data(), sense: Data(sense), residual: 0)
        }
        guard cdb.count >= 10, cdb[0] == 0xA0 else { return nil }
        // One entry, LUN 0; none when only well-known LUNs are asked for.
        let list: [UInt8] = cdb[2] == 0x01
            ? [UInt8](repeating: 0, count: 8)
            : [0, 0, 0, 8] + [UInt8](repeating: 0, count: 12)
        let allocation = cdb[6..<10].reduce(0) { $0 << 8 | Int($1) }
        let data = Data(list.prefix(min(allocation, Int(transferLength))))
        return Initiator.RawResult(status: 0, dataIn: data, sense: Data(),
                                   residual: Int(transferLength) - data.count)
    }
}
