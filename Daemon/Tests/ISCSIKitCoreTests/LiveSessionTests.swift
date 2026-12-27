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

    override func setUpWithError() throws {
        let script = URL(fileURLWithPath: #filePath)
            .appendingPathComponent("../../../../Tests/fake-target/fake_target.py").standardized
        target = Process()
        target.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        target.arguments = [script.path]
        let pipe = Pipe()
        target.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            self?.lock.withLock { self?.log += text.split(separator: "\n").map(String.init) }
        }
        try target.run()
        XCTAssertTrue(wait { self.events("port").count == 1 })
        let url = Initiator.TargetURL(portal: "127.0.0.1:\(events("port")[0])", target: "iqn.test:t",
                                      lun: 0, chap: nil, targetChap: nil)
        let queue = queue
        worker = SessionWorker(
            makeTransport: { LibiscsiTransport(url: url, queue: queue) },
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
        let capacity = try initiator.readCapacity(lun: 0)
        let identity = try initiator.identity(of: url, capacity: capacity)
        XCTAssertNotEqual(identity, 0)
        XCTAssertEqual(identity, try initiator.identity(of: url, capacity: capacity))
        let grown = TargetCapacity(blocks: capacity.blocks + 1, blockSize: capacity.blockSize)
        XCTAssertNotEqual(identity, try initiator.identity(of: url, capacity: grown))
        initiator.disconnect()
    }

    override func tearDown() {
        timer?.cancel()
        queue.sync { worker?.stop() }
        target.terminate()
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
    private func submit(lba: UInt64, write: UInt8? = nil, blocks: UInt32 = 32, timeout: UInt64 = 30_000) -> UInt64 {
        seq += 1
        var cdb = Data([write == nil ? 0x88 : 0x8A, 0])
        withUnsafeBytes(of: lba.bigEndian) { cdb.append(contentsOf: $0) }
        withUnsafeBytes(of: blocks.bigEndian) { cdb.append(contentsOf: $0) }
        cdb.append(contentsOf: [0, 0])
        let length = blocks * 512
        let command = SCSICommand(
            seq: seq, taskID: seq, targetID: 0, clientEpoch: 1, cdb: cdb,
            direction: write == nil ? .read : .write, transferLength: length,
            payload: write.map { Data(repeating: $0, count: Int(length)) } ?? Data(),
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

    private func assertFailed(_ seq: UInt64, line: UInt = #line) {
        guard case .transportFailure? = outcome(seq) else { return XCTFail("not failed once", line: line) }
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
        let lost = submit(lba: 1000, write: 7)
        assertFailed(lost)
        assertData(submit(lba: 1000), 0)  // the write was not sent again
        XCTAssertEqual(events("write"), ["1000"])
        XCTAssertEqual(events("login").count, 2)
        XCTAssertEqual(Set(events("login")).count, 1, "the ISID must not change")
    }

    func testExecutedButUnansweredWriteIsNotRepeated() {
        assertFailed(submit(lba: 1003, write: 9))
        assertData(submit(lba: 1003), 9)
        XCTAssertEqual(events("write"), ["1003"])
    }

    func testUnansweredCommand() {
        let start = Date()
        guard case .timedOut? = outcome(submit(lba: 1001, timeout: 1000)) else { return XCTFail("not timed out") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        assertData(submit(lba: 1001), 0)
    }

    func testSilentPeerIsNoticedByPings() {
        assertFailed(submit(lba: 1002, timeout: 60_000))
        assertData(submit(lba: 1002), 0)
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
}
