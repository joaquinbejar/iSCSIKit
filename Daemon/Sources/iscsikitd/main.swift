import CryptoKit
import Foundation
import ISCSIKitCore

// iscsikitd — iSCSIKit daemon CLI.
//
//   iscsikitd discover <portal>
//   iscsikitd probe                                  (Probe.Request on stdin, for the app)
//   iscsikitd info <iscsi-url>
//   iscsikitd verify <iscsi-url>                     (raw READ(16) smoke test)
//   iscsikitd readback <iscsi-url> --lba N [--blocks M]
//                                                    (independent READ over
//                                                     libiscsi: sha256 of a
//                                                     region, bypassing the dext)
//   iscsikitd bench <iscsi-url> [--mib N] [--write --lba START]
//                                                    (sequential throughput, no dext)
//   iscsikitd serve <iscsi-url> [<iscsi-url>...]     (needs the dext installed)
//   iscsikitd serve --config [path] [--idle]         (target list from JSON, for launchd)
//   iscsikitd status|stop|connect|disconnect ...     (asks the running daemon)
//
// iscsi-url: iscsi://[user[%pass]@]host[:port]/target-iqn/lun
// CHAP credentials travel inside the URL (or LIBISCSI_CHAP_USERNAME /
// LIBISCSI_CHAP_PASSWORD environment variables).

func fail(_ message: String) -> Never {
    _ = Output.flush(seconds: 2)
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

// stdout is a pipe when the app runs us; without this the pump's periodic
// stats sit in a 4 KiB stdio buffer instead of reaching the log.
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = CommandLine.arguments
guard arguments.count >= 3 || ["retire-driver", "status", "stop", "probe"].contains(arguments.last) else {
    fail("""
    usage:
      iscsikitd discover <portal>
      iscsikitd info <iscsi-url>
      iscsikitd verify <iscsi-url>
      iscsikitd readback <iscsi-url> --lba N [--blocks M]           (sha256 of a region, no dext)
      iscsikitd bench <iscsi-url> [--mib N] [--write --lba START]   (transport-level throughput)
      iscsikitd serve <iscsi-url> [<iscsi-url>...]
      iscsikitd retire-driver           (stop an outdated driver; refused while it has disks)
      iscsikitd serve --config [path] [--idle]   (default: ~/Library/Application Support/iSCSIKit/targets.json;
                                                  idle: connect nothing until asked)
      iscsikitd status [--json] | stop [--config path]   (of the running daemon)
      iscsikitd connect|disconnect <iqn/lun>|--all [--config path]

    iscsi-url: iscsi://[user[%pass]@]host[:port]/target-iqn/lun
    mutual CHAP: LIBISCSI_CHAP_TARGET_USERNAME / LIBISCSI_CHAP_TARGET_PASSWORD
    """)
}

do {
    switch arguments[1] {
    case "discover":
        let initiator = try Initiator()
        let targets = try initiator.discoverTargets(portal: arguments[2])
        if targets.isEmpty { print("no targets") }
        for target in targets {
            print(target.name)
            for portal in target.portals { print("  portal: \(portal)") }
        }
    case "info":
        let initiator = try Initiator()
        let url = try initiator.parseURL(arguments[2])
        try initiator.connect(to: url)
        defer { initiator.disconnect() }
        let device = try initiator.inquiry(lun: url.lun)
        let capacity = try initiator.readCapacity(lun: url.lun)
        let gib = Double(capacity.bytes) / 1_073_741_824
        print("device: \(device)")
        print("capacity: \(capacity.blocks) blocks x \(capacity.blockSize) B = \(String(format: "%.1f", gib)) GiB")
        // Byte 7 of standard INQUIRY: CmdQue (bit 1) tells the host it may
        // keep several tagged commands outstanding; without it macOS issues
        // one task at a time to the LUN.
        let raw = try initiator.inquiryData(lun: url.lun)
        if raw.count > 7 {
            let b7 = raw[7]
            print("inquiry byte 7: 0x\(String(format: "%02x", b7))  CmdQue=\(b7 & 0x02 != 0 ? 1 : 0)  version=\(raw[2])  bytes=\(raw.count)")
        }
    case "verify":
        // Exercises the exact raw-CDB path `serve` uses: READ(16) of LBA 0.
        let initiator = try Initiator()
        let url = try initiator.parseURL(arguments[2])
        try initiator.connect(to: url)
        defer { initiator.disconnect() }
        let capacity = try initiator.readCapacity(lun: url.lun)
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88  // READ(16)
        let blocks: UInt32 = 8
        withUnsafeBytes(of: UInt32(blocks).bigEndian) { cdb.replaceSubrange(10..<14, with: $0) }
        let result = try initiator.execute(
            lun: url.lun, cdb: Data(cdb), direction: .read,
            transferLength: blocks * capacity.blockSize)
        guard result.status == 0 else {
            fail("READ(16) failed: status 0x\(String(result.status, radix: 16)), sense \(result.sense.map { String(format: "%02x", $0) }.joined())")
        }
        let zeros = result.dataIn.allSatisfy { $0 == 0 }
        print("READ(16) OK: \(result.dataIn.count) bytes from LBA 0\(zeros ? " (all zeros)" : "")")
    case "readback":
        // Independent verification path: reads a region straight over
        // libiscsi, so what it reports never passed through the dext.
        var lba: UInt64? = nil
        var blocks: UInt32 = 32
        var i = 3
        while i < arguments.count {
            switch arguments[i] {
            case "--lba": i += 1; lba = UInt64(arguments[i])
            case "--blocks": i += 1; blocks = UInt32(arguments[i]) ?? blocks
            default: fail("unknown readback option: \(arguments[i])")
            }
            i += 1
        }
        guard let startLBA = lba else { fail("readback requires --lba N") }
        let initiator = try Initiator(initiatorName: "iqn.2026-08.com.taunais.iscsikit:readback")
        let url = try initiator.parseURL(arguments[2])
        try initiator.connect(to: url)
        defer { initiator.disconnect() }
        let capacity = try initiator.readCapacity(lun: url.lun)
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0x88  // READ(16)
        withUnsafeBytes(of: startLBA.bigEndian) { cdb.replaceSubrange(2..<10, with: $0) }
        withUnsafeBytes(of: blocks.bigEndian) { cdb.replaceSubrange(10..<14, with: $0) }
        let length = blocks * capacity.blockSize
        let result = try initiator.execute(lun: url.lun, cdb: Data(cdb),
                                           direction: .read, transferLength: length)
        guard result.status == 0 else {
            fail("READ(16) failed at LBA \(startLBA): status 0x\(String(result.status, radix: 16)) sense \(result.sense.map { String(format: "%02x", $0) }.joined())")
        }
        guard result.dataIn.count == Int(length) else {
            fail("short read at LBA \(startLBA): \(result.dataIn.count) of \(length) bytes")
        }
        let digest = SHA256.hash(data: result.dataIn).map { String(format: "%02x", $0) }.joined()
        let nonzero = result.dataIn.reduce(0) { $1 != 0 ? $0 + 1 : $0 }
        print("LBA \(startLBA) + \(blocks) blocks (\(length) B): sha256 \(digest)")
        print("  nonzero bytes: \(nonzero) of \(length)")
    case "bench":
        // Sequential throughput of the iSCSI transport itself, through the
        // same execute() path `serve` uses, at queue depth 1 (which is what
        // the serial task pump gives the kernel today). Reads start at LBA 0.
        // Writes are opt-in, need an explicit start LBA and overwrite that
        // region with a pattern; a read-back of the first block proves the
        // data landed (this is the path the dext cannot exercise on macOS 26).
        var mib = 256
        var doWrite = false
        var writeLBA: UInt64? = nil
        var i = 3
        while i < arguments.count {
            switch arguments[i] {
            case "--mib": i += 1; mib = Int(arguments[i]) ?? mib
            case "--write": doWrite = true
            case "--lba": i += 1; writeLBA = UInt64(arguments[i])
            default: fail("unknown bench option: \(arguments[i])")
            }
            i += 1
        }
        if doWrite && writeLBA == nil { fail("--write requires --lba START (the region is overwritten)") }
        // A distinct initiator name so the bench session never reinstates
        // (kicks out) the daemon's session on the same target.
        let initiator = try Initiator(initiatorName: "iqn.2026-08.com.taunais.iscsikit:bench")
        let url = try initiator.parseURL(arguments[2])
        try initiator.connect(to: url)
        defer { initiator.disconnect() }
        let capacity = try initiator.readCapacity(lun: url.lun)
        let blockSize = capacity.blockSize
        func cdb16(_ opcode: UInt8, lba: UInt64, blocks: UInt32) -> Data {
            var cdb = [UInt8](repeating: 0, count: 16)
            cdb[0] = opcode
            withUnsafeBytes(of: lba.bigEndian) { cdb.replaceSubrange(2..<10, with: $0) }
            withUnsafeBytes(of: blocks.bigEndian) { cdb.replaceSubrange(10..<14, with: $0) }
            return Data(cdb)
        }
        func run(label: String, opcode: UInt8, startLBA: UInt64, ioSize: Int, pattern: Data?) throws {
            let blocks = UInt32(ioSize / Int(blockSize))
            let ops = (mib * 1_048_576) / ioSize
            var lba = startLBA
            var worst = 0.0
            let t0 = Date()
            for _ in 0..<ops {
                let t = Date()
                let r = try initiator.execute(
                    lun: url.lun, cdb: cdb16(opcode, lba: lba, blocks: blocks),
                    direction: pattern == nil ? .read : .write,
                    transferLength: UInt32(ioSize), dataOut: pattern?[...])
                guard r.status == 0 else {
                    fail("\(label) failed at LBA \(lba): status 0x\(String(r.status, radix: 16)) sense \(r.sense.map { String(format: "%02x", $0) }.joined())")
                }
                // A short read still returns GOOD; a throughput figure computed
                // from fewer bytes than requested would be a lie. Require the
                // full transfer.
                if pattern == nil, r.dataIn.count != ioSize {
                    fail("\(label) short read at LBA \(lba): got \(r.dataIn.count) of \(ioSize) bytes")
                }
                worst = max(worst, Date().timeIntervalSince(t))
                lba += UInt64(blocks)
            }
            let secs = Date().timeIntervalSince(t0)
            let mbs = Double(ops * ioSize) / 1_048_576 / secs
            print(String(format: "%@ %6dK x %5d: %7.1f MiB/s  %6.0f IOPS  avg %5.2f ms  max %5.1f ms",
                         label, ioSize / 1024, ops, mbs, Double(ops) / secs, secs / Double(ops) * 1000, worst * 1000))
        }
        let sizes = [16 * 1024, 64 * 1024, 256 * 1024, 1_048_576]
        print("target \(url.description), block \(blockSize) B, \(mib) MiB per size, queue depth 1")
        for ioSize in sizes {
            try run(label: "READ(16) ", opcode: 0x88, startLBA: 0, ioSize: ioSize, pattern: nil)
        }
        if doWrite, let start = writeLBA {
            for ioSize in sizes {
                var pattern = Data(count: ioSize)
                for j in stride(from: 0, to: ioSize, by: 4) {
                    let v = UInt32(truncatingIfNeeded: 0xA5C3_0000 &+ UInt32(j / 4))
                    withUnsafeBytes(of: v) { pattern.replaceSubrange(j..<j + 4, with: $0) }
                }
                try run(label: "WRITE(16)", opcode: 0x8A, startLBA: start, ioSize: ioSize, pattern: pattern)
                // Verify EVERY region just written, not only the first, and
                // abort the whole run on any mismatch or read failure — the
                // point is to prove the write landed, so a silent difference
                // must never pass.
                let blocks = UInt32(ioSize / Int(blockSize))
                let ops = (mib * 1_048_576) / ioSize
                var lba = start
                for _ in 0..<ops {
                    let back = try initiator.execute(
                        lun: url.lun, cdb: cdb16(0x88, lba: lba, blocks: blocks),
                        direction: .read, transferLength: UInt32(ioSize))
                    guard back.status == 0 else {
                        fail("verify read failed at LBA \(lba): status 0x\(String(back.status, radix: 16)) sense \(back.sense.map { String(format: "%02x", $0) }.joined())")
                    }
                    guard back.dataIn == pattern else {
                        fail("verify MISMATCH at LBA \(lba): \(ioSize / 1024)K region read back differs from what was written")
                    }
                    lba += UInt64(blocks)
                }
                print("  verified \(ops * ioSize / 1_048_576) MiB (\(ops) x \(ioSize / 1024)K) read back, all match")
            }
        }
    case "probe":
        let request = try JSONDecoder().decode(Probe.Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
        FileHandle.standardOutput.write(try JSONEncoder().encode(Probe.run(request)))
    case "retire-driver":
        try DextClient(queue: .main, anyVersion: true).retire()
    case "serve":
        if arguments[2] == "--config" {
            let rest = arguments[3...].filter { $0 != "--idle" }
            let path = rest.first.map { URL(fileURLWithPath: $0) } ?? DaemonConfig.defaultPath
            try SessionPump().run(.file(path), idle: arguments.contains("--idle"))
        } else {
            try SessionPump().run(.list(arguments[2...].map { DaemonConfig.TargetEntry(url: $0) }))
        }
    case "status", "connect", "disconnect", "stop":
        // Of the daemon that serves the default target list, or the one given.
        var rest = Array(arguments[2...])
        var path = DaemonConfig.defaultPath
        if let index = rest.firstIndex(of: "--config"), index + 1 < rest.count {
            path = URL(fileURLWithPath: rest[index + 1])
            rest.removeSubrange(index...index + 1)
        }
        let json = rest.contains("--json")
        rest.removeAll { $0 == "--json" }
        let command = Control.Request.Command(rawValue: arguments[1])!
        guard command != .connect && command != .disconnect || rest.count == 1 else {
            fail("which target? Give its IQN and LUN as iqn/lun, or --all")
        }
        let reply = try Control.send(.init(command, target: rest.first == "--all" ? nil : rest.first),
                                     to: Control.path(besides: path))
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(reply), as: UTF8.self))
        } else {
            for target in reply.targets {
                print(([target.key, target.state.rawValue, target.writable ? "writable" : nil, target.disk]
                       + target.volumes + [target.problem]).compactMap { $0 }.joined(separator: "\t"))
            }
        }
        if let error = reply.error { fail(error) }
    default:
        fail("unknown command: \(arguments[1])")
    }
} catch {
    fail("error: \(error)")
}
