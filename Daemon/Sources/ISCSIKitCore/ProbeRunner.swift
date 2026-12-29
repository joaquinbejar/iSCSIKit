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
                reply.luns = try initiator.luns().compactMap { number in
                    // Not every LUN is a disk that is ready.
                    guard let capacity = try? initiator.readCapacity(lun: number) else { return nil }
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
        try check(iscsi_set_timeout(context, seconds))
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
        try check(iscsi_connect_sync(context, portal))
        // The portal answered: closing now means it does not want us.
        guard iscsi_login_sync(context) == 0 else {
            let error = lastError()
            if case .libiscsi(let text) = error, !text.hasPrefix("The target does not accept") { throw error }
            throw ISCSIError.refused
        }
    }

    /// REPORT LUNS.
    func luns() throws -> [Int32] {
        guard let task = iscsi_reportluns_sync(context, 0, 8 + 256 * 8) else { throw lastError() }
        defer { scsi_free_scsi_task(task) }
        guard task.pointee.status == SCSI_STATUS_GOOD.rawValue, let base = task.pointee.datain.data else {
            throw lastError()
        }
        let data = UnsafeRawBufferPointer(start: base, count: Int(task.pointee.datain.size))
        return Self.lunNumbers(Data(data))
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
