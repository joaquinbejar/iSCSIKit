import CLibISCSI
import Foundation

extension Probe {
    /// Changes nothing on the target. Blocks for some seconds.
    public static func run(_ request: Request) -> Reply {
        var reply = Reply()
        do {
            let initiator = try Initiator()
            try initiator.setLoginTimeout(LibiscsiTransport.loginTimeout)
            let chap = request.username.map {
                CHAPCredentials(username: $0, password: request.secrets.password ?? "")
            }
            let mutual = request.mutualUsername.map {
                CHAPCredentials(username: $0, password: request.secrets.mutualPassword ?? "")
            }
            if let target = request.target {
                try initiator.logIn(portal: request.portal, target: target, chap: chap, targetChap: mutual)
                defer { initiator.disconnect() }
                _ = initiator.isReady(lun: 0)  // some targets answer REPORT LUNS with that too
                reply.luns = try initiator.luns().compactMap { number in
                    // Not every LUN is a disk that is ready.
                    guard initiator.isReady(lun: number), let capacity = try? initiator.readCapacity(lun: number) else { return nil }
                    return LUN(number: number, model: (try? initiator.inquiry(lun: number)) ?? "", bytes: capacity.bytes)
                }
            } else {
                reply.targets = try initiator.discoverTargets(portal: request.portal, chap: chap).map(\.name).sorted()
            }
        } catch ISCSIError.refused {
            reply.refused = true
        } catch {
            reply.error = "\(error)"
        }
        return reply
    }
}

extension Initiator {
    func setLoginTimeout(_ seconds: Int32) throws {
        try setTimeout(seconds)
        iscsi_set_noautoreconnect(context, 1)
    }

    /// Logs in without touching any LUN.
    func logIn(portal: String, target: String, chap: CHAPCredentials?, targetChap: CHAPCredentials?) throws {
        try check(iscsi_set_session_type(context, ISCSI_SESSION_NORMAL))
        try check(iscsi_set_targetname(context, target))
        if let targetChap {
            try check(iscsi_set_target_username_pwd(context, targetChap.username, targetChap.password))
        }
        if let chap { try check(iscsi_set_initiator_username_pwd(context, chap.username, chap.password)) }
        try wait { iscsi_connect_async(context, portal, $0, $1) }
        // The portal answered: closing now means it does not want us.
        do { try wait { iscsi_login_async(context, $0, $1) } } catch ISCSIError.libiscsi(let text)
            where text.hasPrefix("The target does not accept") { throw ISCSIError.refused }
    }

    /// The first commands to a LUN only return what happened to it before the
    /// login (unit attention), one event each.
    func isReady(lun: Int32) -> Bool {
        for _ in 0..<10 {
            guard let result = try? execute(lun: lun, cdb: Data(count: 6), direction: .none, transferLength: 0) else {
                return false
            }
            if result.status == 0 { return true }
            guard result.sense.count > 2, result.sense[2] & 0x0F == 0x06 else { return false }
        }
        return false
    }

    /// REPORT LUNS.
    func luns() throws -> [Int32] {
        // Up to 256 LUNs.
        Self.lunNumbers(try query(lun: 0, cdb: [0xA0, 0, 0, 0, 0, 0, 0, 0, 0x08, 0x08, 0, 0], length: 8 + 256 * 8))
    }

    /// Single-level addresses only (SAM-5, 4.7): peripheral device and flat space.
    static func lunNumbers(_ data: Data) -> [Int32] {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return [] }
        let length = bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }
        return stride(from: 8, to: min(bytes.count, 8 + length) - 7, by: 8).compactMap { at in
            guard bytes[(at + 2)..<(at + 8)].allSatisfy({ $0 == 0 }) else { return nil }
            switch bytes[at] >> 6 {
            case 0: return bytes[at] == 0 ? Int32(bytes[at + 1]) : nil
            case 1: return Int32(bytes[at] & 0x3F) << 8 | Int32(bytes[at + 1])
            default: return nil
            }
        }
    }
}
