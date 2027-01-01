import CLibISCSI
import Foundation
import XCTest
@testable import ISCSIKitCore

/// The worker over real libiscsi, against Tests/fake-target on 127.0.0.1.
final class LiveSessionTests: XCTestCase, @unchecked Sendable {
    private var target: Process!
    private var worker: SessionWorker!
    private let queue = DispatchQueue(label: "session")
    private var timer: DispatchSourceTimer!
    private let lock = NSLock()
    private var log: [String] = []
    private var outcomes: [UInt64: [CommandOutcome]] = [:]
    private var seq: UInt64 = 0

    override func setUpWithError() throws { try launch() }

    private func launch(_ arguments: [String] = [], writable: Bool = true,
                        chap: CHAPCredentials? = nil, targetChap: CHAPCredentials? = nil) throws {
        let script = URL(fileURLWithPath: #filePath)
            .appendingPathComponent("../../../../Tests/fake-target/fake_target.py").standardized
        if target?.isRunning == true { target.terminate() }  // the one from setUp
        target = Process()
        target.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        target.arguments = [script.path] + arguments
        let pipe = Pipe()
        target.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return handle.readabilityHandler = nil }  // at the end it would be called forever
            let text = String(decoding: data, as: UTF8.self)
            self?.lock.withLock { self?.log += text.split(separator: "\n").map(String.init) }
        }
        try target.run()
        XCTAssertTrue(wait { self.events("port").count == 1 })
        let url = Initiator.TargetURL(portal: "127.0.0.1:\(events("port")[0])", target: "iqn.test:t",
                                      lun: 0, chap: chap, targetChap: targetChap)
        let queue = queue
        worker = SessionWorker(
            makeTransport: { LibiscsiTransport(url: url, queue: queue, endEarlierCommands: writable) },
            runLater: { queue.async(execute: $0) },
            now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 },
            report: { [weak self] command, outcome in
                self?.lock.withLock { self?.outcomes[command.seq, default: []].append(outcome) }
            })
        try queue.sync { try worker.start() }
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.2)
        timer.setEventHandler { [weak self] in self?.worker.tick() }
        timer.resume()
    }

    func testIdentityFollowsTheLUNAndNotJustItsAddress() throws {
        let url = Initiator.TargetURL(portal: "127.0.0.1:\(events("port")[0])", target: "iqn.test:t",
                                      lun: 0, chap: nil, targetChap: nil)
        let initiator = try Initiator()
        try initiator.connect(to: url)
        XCTAssertEqual(iscsi_get_portal_group(initiator.context), 2, "its tag, 1, plus one")
        let capacity = try initiator.readCapacity(lun: 0)
        let identity = try initiator.identity(of: url, capacity: capacity)
        XCTAssertNotEqual(identity, 0)
        XCTAssertEqual(identity, try initiator.identity(of: url, capacity: capacity))
        let grown = TargetCapacity(blocks: capacity.blocks + 1, blockSize: capacity.blockSize)
        XCTAssertNotEqual(identity, try initiator.identity(of: url, capacity: grown))
        initiator.disconnect()
    }

    func testFindingTargetsAndLUNs() throws {
        let portal = "127.0.0.1:\(events("port")[0])"
        let found = Probe.run(.init(portal: portal))
        XCTAssertEqual(found.targets, ["iqn.test:b.last", "iqn.test:t"])
        XCTAssertNil(found.error)
        XCTAssertEqual(found.targets.map(Probe.shortName), ["last", "t"])
        let inside = Probe.run(.init(portal: portal, target: "iqn.test:t"))
        XCTAssertEqual(inside.luns, [.init(number: 0, model: "FAKE TARGET", bytes: 2 << 20)])
        XCTAssertEqual(lock.withLock { log.filter { $0 == "reset" }.count }, 1, "only the one of this test's own session")

        tearDown()
        forget()
        try launch(["--power-on", "--chap", "me", "made-up-pass1"],
                   chap: .init(username: "me", password: "made-up-pass1"))
        var closed = Probe.Request(portal: "127.0.0.1:\(events("port")[0])", target: "iqn.test:t")
        XCTAssertTrue(Probe.run(closed).refused, "\(Probe.run(closed))")
        closed.username = "me"
        closed.secrets.password = "another-pass1"
        XCTAssertTrue(Probe.run(closed).refused, "\(Probe.run(closed))")
        closed.secrets.password = "made-up-pass1"
        XCTAssertEqual(Probe.run(closed).luns.count, 1)

        tearDown()
        let down = Probe.run(.init(portal: closed.portal))
        XCTAssertTrue(down.error?.contains("does not accept the connection") == true, down.error ?? "")
        forget()
        try launch()  // for tearDown
    }

    func testABlockedNetworkIsNotBlamedOnTheTarget() {
        for text in ["Connect failed with errno : No route to host(65)",
                     "iscsi_service: socket error No route to host(65) while connecting.",
                     "iscsi_service: socket error Network is unreachable(51) while connecting."] {
            XCTAssertTrue("\(Initiator.explain(text))".contains("Local Network"), text)
        }
        let late = Initiator.explain("iscsi_service: socket error Operation timed out(60) while connecting.")
        XCTAssertTrue("\(late)".contains("did not answer in time"), "\(late)")
    }

    /// Whatever listens there, and wherever it hangs up, the answer is an error.
    func testAServerThatIsNotISCSI() throws {
        for (reply, afterLogin) in [("", false), ("HTTP/1.1 400 Bad Request\r\n\r\n", false), ("", true)] {
            let server = Process(), output = Pipe()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = ["-u", "-c", """
                import socket, sys
                s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1])
                while True:
                    c, _ = s.accept(); c.settimeout(5)
                    try:
                        h = c.recv(65536)
                        if \(afterLogin ? "True" : "False"):  # accept the login; the first command gets no answer
                            c.sendall(bytes([0x23, 0x87, 0, 0]) + bytes(4) + h[8:14] + b"\\0\\1" + h[16:20] + bytes(4)
                                      + bytes(4) + h[24:28] + h[24:27] + b"\\xff" + bytes(12))
                            c.recv(65536)
                        else:
                            c.sendall(bytes.fromhex("\(Data(reply.utf8).map { String(format: "%02x", $0) }.joined())"))
                    except OSError: pass
                    c.close()
                """]
            server.standardOutput = output
            try server.run()
            defer { server.terminate() }
            let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            for target in [nil, "iqn.test:t"] {
                let answer = Probe.run(.init(portal: "127.0.0.1:\(port)", target: target))
                XCTAssertTrue(answer.refused || answer.error != nil, "\(answer)")
                XCTAssertEqual(answer.targets, [])
                XCTAssertEqual(answer.luns, [])
            }
            let url = Initiator.TargetURL(portal: "127.0.0.1:\(port)", target: "iqn.test:t", lun: 0, chap: nil, targetChap: nil)
            for _ in 0..<5 {
                let transport = LibiscsiTransport(url: url, queue: queue, endEarlierCommands: true)
                XCTAssertThrowsError(try queue.sync { try transport.login() })
                queue.sync { transport.close() }
            }
        }
    }

    /// The target goes away at every point of the login, one after another.
    func testConnectionLostAtEveryStepOfTheLogin() throws {
        tearDown()
        forget()
        let server = Process(), output = Pipe()
        server.executableURL = target.executableURL
        server.arguments = target.arguments! + ["--cut", "40"]
        server.standardOutput = output
        try server.run()
        defer { server.terminate() }
        let first = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = first.split(whereSeparator: \.isWhitespace)[1]
        let url = Initiator.TargetURL(portal: "127.0.0.1:\(port)", target: "iqn.test:t", lun: 0, chap: nil, targetChap: nil)
        var failed = 0, worked = false
        while !worked, failed < 200 {
            let transport = LibiscsiTransport(url: url, queue: queue, endEarlierCommands: true) {
                _ = try $0.identity(of: url, capacity: try $0.readCapacity(lun: 0))
            }
            do { try queue.sync { try transport.login() }; worked = true } catch { failed += 1 }
            queue.sync { transport.close() }
        }
        XCTAssertTrue(worked)
        XCTAssertGreaterThan(failed, 15)
    }

    func testLUNNumbers() {
        func list(_ entries: [[UInt8]]) -> [Int32] {
            Initiator.lunNumbers(Data([0, 0, 0, UInt8(entries.count * 8), 0, 0, 0, 0] + entries.flatMap { $0 + [0, 0, 0, 0, 0, 0] }))
        }
        XCTAssertEqual(list([[0, 0], [0, 7], [0x41, 0x02], [0xC1, 0x01]]), [0, 7, 258])  // the last is a well-known LUN
        XCTAssertEqual(Initiator.lunNumbers(Data([0, 0, 0, 64, 0, 0, 0, 0])), [], "cut short")
        XCTAssertEqual(Initiator.lunNumbers(Data()), [])
    }

    func testCHAP() throws {
        let mine = CHAPCredentials(username: "me", password: "s3%cr/et-made-up")
        let theirs = CHAPCredentials(username: "nas", password: "m1rr@r-made-up")
        let one = ["--chap", mine.username, mine.password]
        let both = one + [theirs.username, theirs.password]
        func attempt(_ arguments: [String], _ chap: CHAPCredentials?, _ targetChap: CHAPCredentials? = nil,
                     accepted: Bool, line: UInt = #line) {
            tearDown()
            worker = nil
            forget()
            do {
                try launch(arguments, chap: chap, targetChap: targetChap)
                XCTAssertTrue(accepted, "logged in", line: line)
                let seq = submit(lba: 0, write: 0x5A)
                guard case .answered(let raw)? = outcome(seq) else { return XCTFail("no answer", line: line) }
                XCTAssertEqual(raw.status, 0, line: line)
            } catch {
                XCTAssertFalse(accepted, "\(error)", line: line)
                for secret in [mine.password, theirs.password, "another-made-up"] {
                    XCTAssertFalse("\(error)".contains(secret), line: line)
                }
            }
        }
        func wrong(_ user: String) -> CHAPCredentials { .init(username: user, password: "another-made-up") }
        attempt(one, mine, accepted: true)
        attempt(one, wrong("me"), accepted: false)
        attempt(one, nil, accepted: false)
        attempt(both, mine, theirs, accepted: true)
        attempt(both, mine, wrong("nas"), accepted: false)  // the target proves nothing
    }

    private func forget() {
        lock.withLock {
            log = []
            outcomes = [:]
        }
    }

    override func tearDown() {
        timer?.cancel()
        queue.sync { worker?.stop() }
        if target.isRunning { target.terminate() }
    }

    private func wait(_ seconds: Double = 15, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            usleep(10_000)
        }
        return false
    }

    private func events(_ kind: String) -> [String] {
        lock.withLock { log.filter { $0.hasPrefix(kind + " ") }.map { String($0.dropFirst(kind.count + 1)) } }
    }

    @discardableResult
    private func submit(lba: UInt64, write: UInt8? = nil, blocks: UInt32 = 32, timeout: UInt64 = 30_000,
                        payload: Data? = nil) -> UInt64 {
        seq += 1
        let reading = write == nil && payload == nil
        var cdb = Data([reading ? 0x88 : 0x8A, 0])
        withUnsafeBytes(of: lba.bigEndian) { cdb.append(contentsOf: $0) }
        withUnsafeBytes(of: blocks.bigEndian) { cdb.append(contentsOf: $0) }
        cdb.append(contentsOf: [0, 0])
        let length = blocks * 512
        let command = SCSICommand(
            seq: seq, taskID: seq, targetID: 0, clientEpoch: 1, cdb: cdb,
            direction: reading ? .read : .write, transferLength: length,
            payload: payload ?? write.map { Data(repeating: $0, count: Int(length)) } ?? Data(),
            deadline: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 + timeout)
        queue.async { self.worker.submit(command) }
        return seq
    }

    private func outcome(_ seq: UInt64, _ seconds: Double = 15) -> CommandOutcome? {
        _ = wait(seconds) { self.lock.withLock { self.outcomes[seq] != nil } }
        return lock.withLock { outcomes[seq]?.count == 1 ? outcomes[seq]?[0] : nil }
    }

    private func assertData(_ seq: UInt64, _ byte: UInt8, line: UInt = #line) {
        guard case .answered(let r)? = outcome(seq) else { return XCTFail("no answer", line: line) }
        XCTAssertEqual(r.status, 0, line: line)
        XCTAssertEqual(r.dataIn, Data(repeating: byte, count: 32 * 512), line: line)
    }

    private func assertWritten(_ seq: UInt64, line: UInt = #line) {
        guard case .answered(let r)? = outcome(seq) else { return XCTFail("no answer", line: line) }
        XCTAssertEqual(r.status, 0, line: line)
        XCTAssertEqual(r.residual, 0, line: line)
    }

    /// A write held in a path that is cut arrives after a newer one went by the other.
    func testALateWriteOfOnePathNeverOverwritesOneOfAnother() throws {
        let port = events("port")[0], relay = URL(fileURLWithPath: #filePath)
            .appendingPathComponent("../../../../Tests/endurance/relay.py").standardized.path
        timer.cancel()
        queue.sync { worker.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cuts = (0..<2).map { dir.appendingPathComponent("cut\($0)") }
        let ports = try (0..<2).map { _ in try Self.freePort() }
        let relays = try ports.indices.map { index in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [relay, "127.0.0.1", port, "\(ports[index])", cuts[index].path]
            try process.run()
            return process
        }
        defer { relays.forEach { $0.terminate() } }
        sleep(1)
        let paths = MultipathTransport.Paths(count: 2), queue = queue
        let now: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 }
        var working: Set<Int> = []
        worker = SessionWorker(
            makeTransport: {
                MultipathTransport(paths: paths, queue: queue, now: now, onPaths: { working = $0 }) { path, session, ends in
                    LibiscsiTransport(url: .init(portal: "127.0.0.1:\(ports[path])", target: "iqn.test:t", lun: 0,
                                                 chap: nil, targetChap: nil, interface: "lo0"),
                                      session: session, queue: queue, endEarlierCommands: ends)
                }
            },
            runLater: { queue.async(execute: $0) }, now: now,
            report: { [weak self] command, outcome in
                self?.lock.withLock { self?.outcomes[command.seq, default: []].append(outcome) }
            })
        try queue.sync { try worker.start() }
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.worker.tick() }
        timer.resume()
        var lost = 0
        for round in 0..<3 {
            // The path that comes back waits before it joins again.
            XCTAssertTrue(wait(20) { queue.sync { !working.isEmpty } })
            let cut = cuts[queue.sync { paths.order[0] }]
            FileManager.default.createFile(atPath: cut.path, contents: nil)
            let late = (0..<4).map { _ in submit(lba: 64, write: UInt8(100 + round), timeout: 600) }
            for seq in late { if case .timedOut? = outcome(seq) { lost += 1 } }
            assertWritten(submit(lba: 64, write: UInt8(round + 1)))
            try FileManager.default.removeItem(at: cut)
            usleep(300_000)
            assertData(submit(lba: 64), UInt8(round + 1))
        }
        XCTAssertGreaterThan(lost, 0, "nothing was held")
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard ok else { throw POSIXError(.EADDRINUSE) }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    func testInterleavedMultiBurstTransfers() {
        // Different data in every block catches a truncated or repeated burst.
        let patterns = [0, 2048].map { start in
            var data = Data()
            for block in start..<(start + 2048) {
                data.append(Data(repeating: UInt8(block % 251), count: 512))
            }
            return data
        }
        let writes = patterns.indices.map { submit(lba: UInt64($0 * 2048), blocks: 2048, payload: patterns[$0]) }
        for s in writes {
            guard case .answered(let r)? = outcome(s) else { return XCTFail("write \(s)") }
            XCTAssertEqual(r.status, 0)
            XCTAssertEqual(r.residual, 0)
        }
        let reads = patterns.indices.map { submit(lba: UInt64($0 * 2048), blocks: 2048) }
        for (index, s) in reads.enumerated() {
            guard case .answered(let r)? = outcome(s) else { return XCTFail("read \(s)") }
            XCTAssertEqual(r.status, 0)
            XCTAssertEqual(r.residual, 0)
            XCTAssertEqual(r.dataIn, patterns[index])
        }
        XCTAssertEqual(events("login").count, 1)
    }

    func testShortBlockReadIsRepeated() {
        guard case .answered(let r)? = outcome(submit(lba: 1005, blocks: 2048)) else { return XCTFail("no answer") }
        XCTAssertEqual(r.dataIn, Data(count: 2048 * 512))
        XCTAssertEqual(events("read"), ["1005", "1005"])
    }

    func testShortBlockWriteIsRepeatedWhole() {
        assertWritten(submit(lba: 1005, write: 7, blocks: 2048))
        guard case .answered(let r)? = outcome(submit(lba: 1005, blocks: 2048)) else {
            return XCTFail("no read after short write")
        }
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.dataIn, Data(repeating: 7, count: 2048 * 512))
        XCTAssertEqual(events("write"), ["1005", "1005"])
    }

    func testParallelWritesAndReads() {
        let writes = (0..<30).map { submit(lba: UInt64($0) * 32, write: UInt8($0 + 1)) }
        for s in writes {
            guard case .answered(let r)? = outcome(s) else { return XCTFail("write \(s)") }
            XCTAssertEqual(r.residual, 0)
        }
        let reads = (0..<30).map { submit(lba: UInt64($0) * 32) }
        for (i, s) in reads.enumerated() { assertData(s, UInt8(i + 1)) }
        XCTAssertEqual(events("login").count, 1)
    }

    func testDroppedConnection() {
        assertWritten(submit(lba: 1000, write: 7))
        assertData(submit(lba: 1000), 7)
        XCTAssertEqual(events("write"), ["1000", "1000"])
        XCTAssertEqual(events("login").count, 2)
        XCTAssertEqual(Set(events("login")).count, 1, "the ISID must not change")
    }

    /// The target ran it and the answer was lost. The write that follows waits
    /// behind its repetition, and is the last word.
    func testExecutedButUnansweredWriteIsRepeatedBeforeNewerOnes() {
        let first = submit(lba: 1003, write: 9), second = submit(lba: 1003, write: 5)
        assertWritten(first)
        assertWritten(second)
        assertData(submit(lba: 1003), 5)
    }

    /// The target answers writes, restarts, and has forgotten them.
    func testWritesLostInARestartAreWrittenAgainBeforeAFlush() throws {
        tearDown()
        forget()
        try launch(["--volatile"])
        for n: UInt64 in 0..<20 { assertWritten(submit(lba: n * 32, write: UInt8(n + 1))) }
        assertWritten(submit(lba: 0, write: 99))  // the last word on these blocks
        kill(target.processIdentifier, SIGUSR1)
        XCTAssertTrue(wait { self.lock.withLock { self.log.contains("restarted") } })
        let flush = flush()
        guard case .answered(let r)? = outcome(flush) else { return XCTFail("no answer to the flush") }
        XCTAssertEqual(r.status, 0)
        let logins = events("login").count
        kill(target.processIdentifier, SIGUSR1)
        XCTAssertTrue(wait { self.events("login").count > logins })
        assertData(submit(lba: 0), 99)
        for n: UInt64 in 1..<20 { assertData(submit(lba: n * 32), UInt8(n + 1)) }
        XCTAssertEqual(events("write").count, 42, "each twice: flushed writes are not kept")
    }

    private func flush() -> UInt64 {
        seq += 1
        let command = SCSICommand(seq: seq, taskID: seq, targetID: 0, clientEpoch: 1, cdb: Data([0x35] + [UInt8](repeating: 0, count: 9)),
                                  direction: .none, transferLength: 0, payload: Data(),
                                  deadline: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 + 30_000)
        queue.async { self.worker.submit(command) }
        return seq
    }

    private func overwriteASlowWrite() -> UInt64 {
        guard case .timedOut(sent: true)? = outcome(submit(lba: 1004, write: 1, timeout: 500)) else {
            XCTFail("not timed out")
            return 0
        }
        guard case .answered(let r)? = outcome(submit(lba: 1004, write: 2)), r.status == 0 else {
            XCTFail("not rewritten")
            return 0
        }
        XCTAssertTrue(wait { self.events("executed").count + self.events("aborted").count == 1 })
        return submit(lba: 1004)
    }

    /// The target still has a write we gave up on. Its retry must be the last word.
    func testAnEarlierWriteNeverLandsOnTopOfItsRetry() {
        assertData(overwriteASlowWrite(), 2)
        XCTAssertEqual(events("aborted"), ["1004"])
    }

    /// The same without the reset: this is what it prevents on a target that
    /// does not end the commands of a replaced session.
    func testWithoutTheResetItWouldLand() throws {
        tearDown()
        forget()
        try launch(writable: false)
        assertData(overwriteASlowWrite(), 1)
    }

    func testTargetThatRefusesTheResetIsNotWritten() throws {
        tearDown()
        forget()
        XCTAssertThrowsError(try launch(["--refuse-reset"]))
        XCTAssertEqual(events("write"), [])
    }

    /// What the socket had not sent yet is discarded, not delivered later.
    func testAbortDiscardsUnsentOutput() throws {
        var pair: [Int32] = [socket(AF_INET, SOCK_STREAM, 0), socket(AF_INET, SOCK_STREAM, 0)]
        // A nonblocking write can return EAGAIN after the peer has already
        // received everything. Keep its window smaller than our send buffer.
        var window: Int32 = 8192, sendBuffer: Int32 = 262144
        var optionSize = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(setsockopt(pair[0], SOL_SOCKET, SO_RCVBUF, &window, optionSize), 0)
        XCTAssertEqual(setsockopt(pair[1], SOL_SOCKET, SO_SNDBUF, &sendBuffer, optionSize), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(pair[0], $0, size), 0)
                XCTAssertEqual(listen(pair[0], 1), 0)
                XCTAssertEqual(getsockname(pair[0], $0, &size), 0)
                XCTAssertEqual(Darwin.connect(pair[1], $0, size), 0)
            }
        }
        let peer = accept(pair[0], nil, nil)
        pair.append(peer)
        let copy = dup(pair[1])
        defer { (pair + [copy]).forEach { Darwin.close($0) } }
        try LibiscsiTransport.discardOutputOnClose(pair[1])
        XCTAssertEqual(fcntl(pair[1], F_SETFL, O_NONBLOCK), 0)
        let chunk = [UInt8](repeating: 1, count: 65_536)
        var queued = 0
        while case let n = Darwin.write(pair[1], chunk, chunk.count), n > 0 { queued += n }
        let writeError = errno
        XCTAssertEqual(writeError, EAGAIN)
        var outstanding: Int32 = 0
        XCTAssertEqual(getsockopt(pair[1], SOL_SOCKET, SO_NWRITE, &outstanding, &optionSize), 0)
        XCTAssertTrue(outstanding > window, "no unsent data to discard")
        LibiscsiTransport.abort(pair[1])  // `copy` is still open
        // macOS can lose the reset when the peer's window is full. The peer then
        // hears nothing, which is fine: it must only never see an orderly end.
        var patience = timeval(tv_sec: 1, tv_usec: 0)
        XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &patience,
                                  socklen_t(MemoryLayout<timeval>.size)), 0)
        var received = 0, last = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        repeat {
            last = Darwin.read(peer, &buffer, buffer.count)
            received += max(last, 0)
        } while last > 0
        let readError = errno
        XCTAssertEqual(last, -1, "closed in order, so everything was delivered")
        XCTAssertTrue([ECONNRESET, EAGAIN].contains(readError), "errno \(readError)")
        XCTAssertLessThan(received, queued)
    }

    func testUnansweredCommand() {
        let start = Date()
        guard case .timedOut(sent: true)? = outcome(submit(lba: 1001, timeout: 1000)) else { return XCTFail("not timed out") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        assertData(submit(lba: 1001), 0)
    }

    /// With the disk unmounted, the kernel can still poll it. The daemon
    /// must return a pending TEST UNIT READY before removing that target.
    func testStopReturnsLostIOAndQueuedReadyProbeBeforeRemoval() {
        let lost = submit(lba: 1001, timeout: 60_000)
        XCTAssertTrue(wait { self.events("read").contains("1001") })
        target.terminate()
        XCTAssertTrue(wait { !self.target.isRunning && self.queue.sync { !self.worker.isConnected } })
        let probe = SCSICommand(seq: lost + 1, taskID: lost + 1, targetID: 0, clientEpoch: 1,
                                cdb: Data(count: 6), direction: .none, transferLength: 0,
                                payload: Data(), deadline: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 + 60_000)
        let intake = DispatchQueue(label: "intake")
        intake.async { self.queue.async { self.worker.submit(probe) } }
        let close = BoundedClose.Work(on: queue) {
            self.timer.cancel()
            self.worker.stop()
        }
        XCTAssertTrue(BoundedClose.run([close], after: .init(on: intake) {}, within: 5))
        for id in [lost, probe.seq] {
            let results = lock.withLock { outcomes[id, default: []] }
            XCTAssertEqual(results.count, 1)
            guard case .transportFailure? = results.first else { return XCTFail("missing close for \(id)") }
        }
    }

    func testSilentPeerIsNoticedByPings() {
        assertData(submit(lba: 1002, timeout: 60_000), 0)
        XCTAssertEqual(events("login").count, 2)
    }

    func testRepeatedResetsUnderLoad() {
        var all: [UInt64] = []
        for round in 0..<20 {
            all += (0..<16).map { submit(lba: UInt64($0) * 32, write: UInt8(round)) }
            if round % 3 == 0 { queue.async { self.worker.reset("test") } }
        }
        for s in all { XCTAssertNotNil(outcome(s), "seq \(s) not reported exactly once") }
        XCTAssertEqual(Set(events("login")).count, 1)
    }

    /// Whoever comes back just as a login runs out of time finds the login's
    /// answer and its deadline together.
    func testATargetThatFreezesUnderLoad() {
        for seconds in [2, 4.8, 7] { freeze(for: seconds) }
        guard case .answered? = outcome(submit(lba: 0, write: 4)) else { return XCTFail("no answer") }
        assertData(submit(lba: 0), 4)
    }

    private func freeze(for seconds: Double) {
        func write() -> [UInt64] { (0..<200).map { submit(lba: UInt64($0 % 30) * 32, write: 1, timeout: 60_000) } }
        let before = write()
        target.suspend()
        let during = write()
        queue.async { self.worker.reset("test") }
        Thread.sleep(forTimeInterval: seconds)
        target.resume()
        for s in before + during { XCTAssertNotNil(outcome(s, 40), "seq \(s) not reported exactly once") }
    }
}
