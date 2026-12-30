import Foundation
import XCTest
@testable import ISCSIKitCore

/// A disk with a volatile cache that answers in any order and can restart.
private final class Disk {
    var cache = [UInt8](repeating: 0, count: 16), platter = [UInt8](repeating: 0, count: 16)
    func restart() { cache = platter }
}

private final class DiskTransport: SCSITransport {
    let disk: Disk
    var pending: [(command: SCSICommand, done: (Result<Initiator.RawResult, Error>) -> Void)] = []
    var onFailure: ((String) -> Void)?, isOverdue: (() -> Bool)?
    var unansweredPings = 0
    var refusals: [UInt8] = []
    init(_ disk: Disk) { self.disk = disk }
    func login() throws {}
    func keepAlive() throws -> Bool { true }
    func send(_ command: SCSICommand, completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws {
        pending.append((command, completion))
    }
    func close() { fail() }
    func fail() {
        let all = pending
        pending = []
        for entry in all { entry.done(.failure(ISCSIError.libiscsi("cut"))) }
        onFailure?("cut")
    }
    func run(_ command: SCSICommand) {
        if command.isFlush { disk.platter = disk.cache } else if let blocks = WriteJournal.write(command.cdb) {
            for b in blocks {
                disk.cache[Int(b)] = command.payload.first ?? 0
                if command.cdb[0] == 0x2A, command.cdb[1] & 8 != 0 { disk.platter[Int(b)] = command.payload[0] }
            }
        }
    }
    func answer(_ index: Int = 0) {
        let entry = pending.remove(at: index)
        if let status = refusals.popLast() {
            return entry.done(.success(.init(status: status, dataIn: Data(), sense: Data([0x70, 0, 3] + [UInt8](repeating: 0, count: 15)), residual: 0)))
        }
        run(entry.command)
        entry.done(.success(.init(status: 0, dataIn: Data(), sense: Data(), residual: 0)))
    }
}

final class WriteJournalTests: XCTestCase {
    private var time: UInt64 = 0, seq: UInt64 = 0
    private var later: [() -> Void] = []
    private var disk = Disk()
    private var transport: DiskTransport!
    private var reports: [UInt64: String] = [:]
    private var worker: SessionWorker!
    private var refusals: [UInt8] = []

    private func start(limit: Int = 1 << 20) throws {
        (time, seq, later, disk, reports) = (0, 0, [], Disk(), [:])
        worker = SessionWorker(
            journalLimit: limit,
            makeTransport: { [unowned self] in
                transport = DiskTransport(disk)
                transport.refusals = refusals
                return transport
            },
            runLater: { [unowned self] in later.append($0) }, now: { [unowned self] in time },
            report: { [unowned self] command, outcome in
                XCTAssertNil(reports[command.seq], "reported twice")
                if case .answered(let r) = outcome { reports[command.seq] = r.status == 0 ? "good" : r.status == 0x28 ? "again" : "bad" } else { reports[command.seq] = "failed" }
            })
        try worker.start()
    }
    private func runLater() { while !later.isEmpty { later.removeFirst()() } }
    @discardableResult private func write(_ value: UInt8, at block: UInt8, count: UInt8 = 1, fua: Bool = false) -> UInt64 {
        submit([0x2A, fua ? 8 : 0, 0, 0, 0, block, 0, 0, count, 0], Data([value]))
    }
    @discardableResult private func flush(immediate: Bool = false) -> UInt64 { submit([0x35, immediate ? 2 : 0, 0, 0, 0, 0, 0, 0, 0, 0], Data()) }
    @discardableResult private func submit(_ cdb: [UInt8], _ payload: Data) -> UInt64 {
        seq += 1
        worker.submit(SCSICommand(seq: seq, taskID: 0, targetID: 0, clientEpoch: 1, cdb: Data(cdb), direction: .write,
                                  transferLength: UInt32(payload.count), payload: payload, deadline: time + 60_000))
        return seq
    }
    private func restart() { disk.restart(); transport.fail(); runLater() }
    private func answerAll() { while !transport.pending.isEmpty { transport.answer() } }

    func testAnsweredWritesReturnInOrderBeforeAnythingElse() throws {
        try start()
        write(1, at: 3); write(2, at: 5); answerAll()
        write(3, at: 3, count: 2); answerAll()
        let lost = write(4, at: 5)
        restart()
        let new = flush()
        XCTAssertEqual(transport.pending.map(\.command.payload), [Data([1]), Data([2])], "the third overlaps the first")
        transport.answer(0)
        XCTAssertEqual(transport.pending.map(\.command.payload), [Data([2]), Data([3])])
        answerAll()
        XCTAssertEqual(reports[lost], "good")
        XCTAssertEqual(reports[new], "good")
        XCTAssertEqual(disk.platter[3...5], [3, 3, 4])
    }

    func testAFlushCoversOnlyWhatWasAnsweredBeforeIt() throws {
        try start()
        write(1, at: 1); answerAll()
        write(2, at: 2); flush(); write(3, at: 3); answerAll()
        restart()
        XCTAssertEqual(Set(transport.pending.map { $0.command.payload[0] }), [2, 3])
    }

    func testWhatIsAlreadySafeIsNotKept() throws {
        try start()
        write(1, at: 1); answerAll(); flush(); answerAll()
        restart()
        XCTAssertTrue(transport.pending.isEmpty)
        write(3, at: 3); answerAll(); flush(immediate: true); answerAll()
        restart()
        XCTAssertEqual(transport.pending.map { $0.command.payload[0] }, [3], "IMMED answers before it is done")
    }

    func testTheReplaySurvivesAnotherLoss() throws {
        try start()
        for n: UInt8 in 0..<10 { write(n + 1, at: n) }
        answerAll()
        restart()
        for _ in 0..<4 { transport.answer() }
        restart()
        XCTAssertEqual(transport.pending.count, 10)
        answerAll()
        XCTAssertEqual(Array(disk.cache[0..<10]), Array(1...10))
    }

    func testAnUnansweredReplayReplacesTheSession() throws {
        try start()
        write(1, at: 1); answerAll(); restart()
        let old = transport
        time += SessionWorker.replayTimeout
        XCTAssertEqual(old?.isOverdue?(), true)
        worker.tick(); runLater()
        XCTAssertFalse(old === transport)
        XCTAssertEqual(transport.pending.count, 1)
    }

    func testOurOwnFlushKeepsTheJournalSmallAndIsNotReported() throws {
        try start(limit: 3 * 4097)
        for n: UInt8 in 0..<3 { write(n, at: n); transport.answer() }
        XCTAssertEqual(transport.pending.map(\.command.isFlush), [true])
        answerAll()
        XCTAssertEqual(reports.count, 3)
        restart()
        XCTAssertTrue(transport.pending.isEmpty)
        for n: UInt8 in 0..<3 { write(n, at: n); transport.answer() }
        restart()
        XCTAssertEqual(reports.count, 6, "a lost flush of ours is nobody's")
        XCTAssertEqual(transport.pending.count, 3)
    }

    /// Nothing is thrown away: with the journal full, commands wait for the flush.
    func testAFullJournalHoldsCommandsUntilItIsFlushed() throws {
        try start(limit: 3 * 4097)
        for n: UInt8 in 0..<6 {
            write(n + 1, at: n)
            transport.answer(transport.pending.count - 1)
        }
        let held = write(7, at: 6)
        XCTAssertEqual(transport.pending.map(\.command.isFlush), [true])
        restart()
        XCTAssertEqual(transport.pending.count, 6)
        answerAll()
        XCTAssertEqual(reports[held], "good")
        XCTAssertEqual(Array(disk.cache[0..<7]), Array(1...7))
    }

    /// Left out of the journal, the older write would come back on top of it.
    func testAWriteWithFUAIsNotUndone() throws {
        try start()
        write(1, at: 3); write(2, at: 3, fua: true); answerAll()
        restart(); answerAll()
        XCTAssertEqual(disk.cache[3], 2)
    }

    func testATargetThatCannotFlushDoesNotStopTheDisk() throws {
        try start(limit: 4097)
        write(1, at: 0); write(2, at: 1)
        transport.answer(); transport.answer()
        let held = write(3, at: 2)
        for round in 0..<6 {
            XCTAssertNil(reports[held])
            XCTAssertEqual(transport.pending.map(\.command.isFlush), [true], "round \(round)")
            transport.refusals = [2]
            transport.answer()
            if round < 5 {
                XCTAssertTrue(transport.pending.isEmpty, "not again at once")
                time += 2_000
                worker.tick()
            }
        }
        answerAll()
        XCTAssertEqual(reports[held], "good")
        XCTAssertEqual(reports[flush()], "bad")
    }

    func testARefusedReplayFailsTheNextFlush() throws {
        try start()
        write(1, at: 1); answerAll()
        refusals = [2]
        defer { refusals = [] }
        restart()
        let next = flush()
        answerAll()
        XCTAssertEqual(reports[next], "bad")
    }

    /// For as long as it takes: this Mac still has the data.
    func testABusyTargetGetsTheReplayAgain() throws {
        try start()
        write(1, at: 1); write(2, at: 1); answerAll()
        restart()
        let next = flush()
        for _ in 0..<20 {
            transport.refusals = [0x28]
            transport.answer()
            XCTAssertTrue(transport.pending.isEmpty, "not again at once")
            time += 1_000
            worker.tick()
        }
        answerAll()
        XCTAssertEqual(reports[next], "good")
        XCTAssertEqual(disk.platter[1], 2)
    }

    /// As macOS sends it to TrueNAS to trim: UNMAP and NDOB, no data.
    /// macOS repeats a flush only after TASK SET FULL.
    func testAFlushWithoutAnAnswerIsAskedForAgain() throws {
        try start()
        write(1, at: 1); answerAll()
        let late = flush(), lateWrite = write(2, at: 2)
        time += 1_000_000
        worker.tick(); runLater()
        XCTAssertEqual(reports[late], "again")
        XCTAssertEqual(reports[lateWrite], "failed", "macOS repeats writes by itself")
        for _ in 0..<5 { answerAll() }
        let refused = flush()
        transport.refusals = [0x08]
        answerAll()
        XCTAssertEqual(reports[refused], "again")
        let good = flush()
        answerAll()
        XCTAssertEqual(reports[good], "good")
        XCTAssertEqual(disk.platter[1], 1)
        let broken = flush()
        transport.refusals = [2]
        answerAll()
        XCTAssertEqual(reports[broken], "bad", "a real error is not hidden")
        let last = flush()
        worker.stop()
        XCTAssertEqual(reports[last], "failed", "nobody is left to repeat it")
    }

    func testWriteSameWithoutDataIsRepeatedToo() throws {
        try start()
        write(1, at: 3); answerAll()
        submit([0x93, 9, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0], Data()); answerAll()
        restart()
        XCTAssertEqual(transport.pending.count, 1, "in order: they overlap")
        XCTAssertEqual(transport.pending[0].command.direction, .write)
        transport.answer()
        XCTAssertEqual(transport.pending.map(\.command.direction), [.none])
        answerAll()
        XCTAssertEqual(disk.cache[3], 0)
    }

    func testWhatCannotBeRepeatedIsRefused() throws {
        try start()
        let seq = submit([0x89] + [UInt8](repeating: 0, count: 15), Data([1]))
        XCTAssertEqual(reports[seq], "bad")
        XCTAssertTrue(transport.pending.isEmpty)
    }

    /// Whatever happens, a good flush means that every write answered before it
    /// was sent is safe, or something newer in its place.
    func testRandomRestartsNeverMakeAFlushLie() throws {
        var random = SystemRandomNumberGenerator()
        var good = 0
        for round in 0..<400 {
            try start(limit: round % 2 == 0 ? 6 * 4097 : 1 << 20)
            var value: UInt8 = 0  // fits: at most 120 steps
            var busy: [UInt8: UInt64] = [:]            // block: its write on the way
            var values: [UInt64: (block: UInt8, value: UInt8)] = [:]
            var answered = [UInt8](repeating: 0, count: 16), promised: [UInt64: [UInt8]] = [:]
            var flushes = 0
            func settle() {
                for (block, old) in busy where reports[old] != nil {
                    let value = values[old]!.value
                    if reports[old] == "good" {
                        answered[Int(block)] = value
                        busy[block] = nil
                    } else {  // lost twice: the kernel tries again
                        values[seq + 1] = (block, value)
                        busy[block] = write(value, at: block)
                    }
                }
                for (seq, promise) in promised where reports[seq] != nil {
                    if reports[seq] == "good" {
                        flushes += 1
                        for b in 0..<16 { XCTAssertGreaterThanOrEqual(disk.platter[b], promise[b], "block \(b) in round \(round)") }
                    }
                    promised[seq] = nil
                }
            }
            for _ in 0..<120 {
                switch Int.random(in: 0..<12, using: &random) {
                case 0...4:
                    let block = UInt8.random(in: 0..<16, using: &random)
                    guard busy[block] == nil else { continue }  // as a file system: one at a time on a block
                    value += 1
                    values[seq + 1] = (block, value)
                    busy[block] = write(value, at: block, fua: Int.random(in: 0..<4, using: &random) == 0)
                case 5: let promise = answered; promised[flush()] = promise
                case 6 where Bool.random(using: &random): disk.restart(); transport.fail()
                case 7 where Bool.random(using: &random):  // run, and the answer lost
                    if let entry = transport.pending.randomElement(using: &random) { transport.run(entry.command) }
                    transport.fail()
                case 8: runLater()
                default: if !transport.pending.isEmpty { transport.answer(Int.random(in: 0..<transport.pending.count, using: &random)) }
                }
                settle()
            }
            runLater()
            while !transport.pending.isEmpty || !busy.isEmpty { answerAll(); settle() }
            XCTAssertEqual(disk.cache, answered)
            good += flushes
        }
        XCTAssertGreaterThan(good, 400)
    }
}
