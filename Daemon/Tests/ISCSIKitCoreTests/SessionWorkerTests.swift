import Foundation
import XCTest
@testable import ISCSIKitCore

private func command(_ seq: UInt64, deadline: UInt64 = 60_000, _ opcode: UInt8 = 0x8A,
                     direction: Initiator.TransferDirection = .write) -> SCSICommand {
    SCSICommand(seq: seq, taskID: seq % 4, targetID: 0, clientEpoch: 1, cdb: Data([opcode]),
                direction: direction, transferLength: 0, payload: Data(), deadline: deadline)
}

private let good = Initiator.RawResult(status: 0, dataIn: Data(), sense: Data(), residual: 0)

private final class FakeTransport: SCSITransport {
    struct Failure: Error {}
    var loginFails = false, sendFails = false, pingFails = false, closed = false
    var pending: [(seq: UInt64, done: (Result<Initiator.RawResult, Error>) -> Void)] = []
    var onFailure: ((String) -> Void)?
    var isOverdue: (() -> Bool)?

    func login() throws { if loginFails { throw Failure() } }
    func send(_ command: SCSICommand,
              completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws {
        XCTAssertFalse(closed)
        if sendFails { throw Failure() }
        pending.append((command.seq, completion))
    }
    var unansweredPings = 0
    var outputQueued = false
    func keepAlive() throws -> Bool {
        if pingFails { throw Failure() }
        if outputQueued { return false }
        unansweredPings += 1
        return true
    }
    /// Like libiscsi: everything pending is called back from inside.
    func close() {
        closed = true
        cancelAll()
    }
    func cancelAll() {
        let all = pending
        pending = []
        for entry in all { entry.done(.failure(Failure())) }
    }
    func answer() { pending.removeFirst().done(.success(good)) }
}

final class SessionWorkerTests: XCTestCase {
    private var time: UInt64 = 0
    private var later: [() -> Void] = []
    private var transports: [FakeTransport] = []
    private var prepare: (FakeTransport) -> Void = { _ in }
    private var reports: [UInt64: [String]] = [:]
    private var worker: SessionWorker!

    override func setUpWithError() throws {
        worker = SessionWorker(
            makeTransport: { [unowned self] in
                XCTAssertTrue(transports.allSatisfy(\.closed), "two sessions at once")
                let t = FakeTransport()
                prepare(t)
                transports.append(t)
                return t
            },
            runLater: { [unowned self] in later.append($0) },
            now: { [unowned self] in time },
            report: { [unowned self] command, outcome in
                let text = switch outcome {
                case .answered: "answered"
                case .transportFailure: "failed"
                case .timedOut(let sent): sent ? "unknown" : "timedOut"
                }
                reports[command.seq, default: []].append(text)
            })
        try worker.start()
    }

    private func runLater() { while !later.isEmpty { later.removeFirst()() } }

    func testAnswer() {
        worker.submit(command(1))
        transports[0].answer()
        XCTAssertEqual(reports, [1: ["answered"]])
    }

    func testLostCommandsGoOutAgainBeforeNewerOnes() {
        for n: UInt64 in 1...3 { worker.submit(command(n)) }
        transports[0].pending.reverse()
        transports[0].cancelAll()
        worker.submit(command(4))
        XCTAssertEqual(reports, [:])
        XCTAssertFalse(transports[0].closed, "replaced from inside a callback")
        runLater()
        XCTAssertEqual(transports.count, 2)
        XCTAssertEqual(transports[1].pending.map(\.seq), [1, 2, 3, 4])
        for _ in 1...4 { transports[1].answer() }
        XCTAssertEqual(reports, [1: ["answered"], 2: ["answered"], 3: ["answered"], 4: ["answered"]])
    }

    /// A command that breaks every session must not do it for ever.
    func testLostTwiceFails() {
        worker.submit(command(1))
        transports[0].cancelAll()
        runLater()
        worker.submit(command(2))
        transports[1].cancelAll()
        runLater()
        XCTAssertEqual(reports, [1: ["failed"]])
        XCTAssertEqual(transports[2].pending.map(\.seq), [2])
    }

    /// PERSISTENT RESERVE OUT, MODE SELECT, COMPARE AND WRITE.
    func testWhatCannotBeRepeatedFails() {
        let opcodes: [UInt8] = [0x5F, 0x15, 0x89]
        for (n, opcode) in opcodes.enumerated() { worker.submit(command(UInt64(n), opcode)) }
        transports[0].cancelAll()
        runLater()
        XCTAssertEqual(reports.values.filter { $0 == ["failed"] }.count, opcodes.count)
        XCTAssertTrue(transports[1].pending.isEmpty)
    }

    func testAFlushIsRepeatedOnlyIfTheTargetCannotHaveRestarted() {
        func outage(seconds: UInt64) {
            transports.last?.unansweredPings = 0
            worker.tick()
            prepare = { $0.loginFails = true }
            transports.last?.onFailure?("cable")
            runLater()
            for second in 1...seconds + 5 where !worker.isConnected {
                if second == seconds { prepare = { _ in } }
                time += 1000
                worker.tick()
            }
        }
        worker.submit(command(1, deadline: 90_000, 0x35))
        outage(seconds: 18)
        XCTAssertEqual(transports.last?.pending.map(\.seq), [1])
        transports.last?.cancelAll()
        runLater()
        XCTAssertEqual(reports, [1: ["failed"]])

        worker.submit(command(2, deadline: 190_000, 0x35))
        worker.submit(command(3, deadline: 190_000))
        outage(seconds: 26)
        XCTAssertEqual(reports[2], ["failed"])
        XCTAssertEqual(transports.last?.pending.map(\.seq), [3])
    }

    func testPeerAnswersOnlyAPingSentAfterTheQuestion() {
        worker.askPeer()
        transports[0].outputQueued = true
        XCTAssertFalse(worker.peerAnswered())
        XCTAssertFalse(worker.peerAnswered(), "nothing was sent, so nothing was answered")
        transports[0].outputQueued = false
        XCTAssertFalse(worker.peerAnswered(), "just sent")
        XCTAssertFalse(worker.peerAnswered())
        XCTAssertEqual(transports[0].unansweredPings, 1, "one ping is enough")
        transports[0].unansweredPings = 0
        XCTAssertTrue(worker.peerAnswered())
    }

    func testALostPeerAnswersWithItsNextLogin() {
        worker.askPeer()
        prepare = { $0.loginFails = true }
        transports[0].pingFails = true
        XCTAssertFalse(worker.peerAnswered())
        XCTAssertFalse(worker.peerAnswered(), "a recovery is due")
        runLater()
        XCTAssertFalse(worker.peerAnswered(), "no session")
        prepare = { _ in }
        time = 60_000
        worker.tick()
        XCTAssertTrue(worker.peerAnswered())
    }

    func testCloseCallbacksAreIgnored() {
        worker.submit(command(1))
        worker.reset("wake")
        worker.reset("wake again")
        runLater()
        XCTAssertEqual(reports, [:])
        XCTAssertEqual(transports[1].pending.map(\.seq), [1])
        XCTAssertEqual(worker.recoveries, 1)
    }

    func testFailureFromAnOldSessionIsIgnored() {
        let old = transports[0].onFailure
        worker.reset("wake")
        runLater()
        old?("late")
        runLater()
        XCTAssertEqual(worker.recoveries, 1)
    }

    func testNoAnswerReplacesTheSession() {
        worker.submit(command(1, deadline: 1000))
        worker.submit(command(2))
        time = 999
        worker.tick()
        XCTAssertTrue(later.isEmpty)
        time = 1000
        worker.tick()
        runLater()
        XCTAssertEqual(reports, [1: ["unknown"]])
        XCTAssertEqual(transports[1].pending.map(\.seq), [2])
    }

    func testOutageHoldsCommandsUntilTheirDeadline() {
        prepare = { $0.loginFails = true }
        worker.submit(command(1, deadline: 10_000))
        transports[0].onFailure?("cable")
        runLater()
        worker.submit(command(2, deadline: 20_000))
        XCTAssertEqual(reports, [:])
        time = 10_000
        worker.tick()
        XCTAssertEqual(reports, [1: ["unknown"]])
        prepare = { _ in }
        time = 19_000
        worker.tick()
        XCTAssertEqual(transports.last?.pending.map(\.seq), [2])
        transports.last?.answer()
        XCTAssertEqual(reports, [1: ["unknown"], 2: ["answered"]])
    }

    /// A write of unknown result, and a target that cannot be reached: it is
    /// reported at its deadline, but its retry leaves only after a login.
    func testNothingFollowsAnUnknownWriteUntilALogin() {
        prepare = { $0.loginFails = true }
        worker.submit(command(1, deadline: 1000))
        time = 1000
        worker.tick()
        runLater()
        XCTAssertEqual(reports, [1: ["unknown"]])
        worker.submit(command(2, deadline: 200_000))  // the kernel's retry
        for _ in 0..<60 {
            time += 1000
            worker.tick()
            runLater()
        }
        XCTAssertGreaterThan(transports.count, 2)
        XCTAssertTrue(transports.dropFirst().allSatisfy { $0.closed && $0.pending.isEmpty })
        XCTAssertEqual(reports, [1: ["unknown"]])
        prepare = { _ in }
        time += 15_000
        worker.tick()
        XCTAssertEqual(transports.last?.pending.map(\.seq), [2])
    }

    func testDequeueThatUsedUpTheTimeIsNeverSent() {
        time = 5000
        worker.submit(command(1, deadline: 5000))
        XCTAssertEqual(reports, [1: ["timedOut"]])
        XCTAssertTrue(transports[0].pending.isEmpty)
    }

    /// Late but true: it is passed on while the session lives, and dropped once
    /// the session has been given up.
    func testGoodAfterTheDeadline() {
        worker.submit(command(1, deadline: 1000))
        time = 1500
        transports[0].answer()
        XCTAssertEqual(reports, [1: ["answered"]])

        worker.submit(command(2, deadline: 2000))
        let late = transports[0].pending[0].done
        time = 2000
        worker.tick()
        runLater()
        late(.success(good))
        XCTAssertEqual(reports[2], ["unknown"])
    }

    func testOverdueSessionMayNotSend() {
        worker.submit(command(1, deadline: 1000))
        XCTAssertEqual(transports[0].isOverdue?(), false)
        time = 1000
        XCTAssertEqual(transports[0].isOverdue?(), true)
        worker.tick()
        runLater()
        XCTAssertEqual(transports[0].isOverdue?(), true, "replaced sessions never send")
        XCTAssertEqual(transports[1].isOverdue?(), false)
    }

    func testClosingDoesNotWaitForAStuckSession() {
        let stuck = DispatchQueue(label: "stuck"), healthy = DispatchQueue(label: "healthy")
        let release = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        stuck.async { release.wait() }
        XCTAssertFalse(BoundedClose.run([.init(on: stuck) {}, .init(on: healthy) { closed.signal() }],
                                        within: 0.2))
        XCTAssertEqual(closed.wait(timeout: .now()), .success)
        release.signal()
        XCTAssertTrue(BoundedClose.run([.init(on: stuck) {}, .init(on: healthy) {}], within: 10))
    }

    func testStopFollowsEverySubmissionAlreadyOnTheIntakeQueue() {
        let intake = DispatchQueue(label: "intake"), session = DispatchQueue(label: "session")
        let ordered = DispatchSemaphore(value: 0)
        intake.async { session.async { ordered.signal() } }
        let gate = BoundedClose.Work(on: intake) { session.async { ordered.signal() } }
        let close = BoundedClose.Work(on: session) {
            XCTAssertEqual(ordered.wait(timeout: .now()), .success)
            XCTAssertEqual(ordered.wait(timeout: .now()), .success)
        }
        XCTAssertTrue(BoundedClose.run([close], after: gate, within: 5))
    }

    func testStuckIntakeCannotRaceSessionClose() {
        let intake = DispatchQueue(label: "intake"), session = DispatchQueue(label: "session")
        let unblock = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        intake.async { unblock.wait() }
        let gate = BoundedClose.Work(on: intake) {}
        let close = BoundedClose.Work(on: session) { closed.signal() }
        XCTAssertFalse(BoundedClose.run([close], after: gate, within: 0.05))
        unblock.signal()
        intake.sync {}
        session.sync {}
        XCTAssertEqual(closed.wait(timeout: .now()), .timedOut)
    }

    func testLoginBackoff() {
        prepare = { $0.loginFails = true }
        worker.reset("cable")
        runLater()
        for t in stride(from: 0, through: 120_000, by: 1000) {
            time = UInt64(t)
            worker.tick()
        }
        XCTAssertTrue((20...30).contains(transports.count), "\(transports.count) logins in two minutes")
    }

    func testRefusedSendAndDeadPeer() {
        transports[0].sendFails = true
        worker.submit(command(1))
        XCTAssertEqual(reports, [1: ["failed"]])
        runLater()
        transports[1].pingFails = true
        worker.submit(command(2))
        worker.tick()
        runLater()
        XCTAssertNil(reports[2])
        XCTAssertEqual(transports.count, 3)
        XCTAssertEqual(transports[2].pending.map(\.seq), [2])
    }

    func testStopReportsEverything() {
        worker.submit(command(1))
        worker.reset("wake")
        worker.submit(command(2))
        worker.stop()
        runLater()
        worker.submit(command(3))
        XCTAssertEqual(reports, [1: ["failed"], 2: ["failed"], 3: ["failed"]])
        XCTAssertEqual(transports.count, 1)
    }

    /// Random sequences: every command reported exactly once, sent on two sessions at most.
    func testRandomSequences() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            time = 0; later = []; transports = []; reports = [:]; prepare = { _ in }
            try setUpWithError()
            var seq: UInt64 = 0
            var sent: [UInt64: Set<Int>] = [:]
            for _ in 0..<80 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0...3:
                    seq += 1
                    worker.submit(command(seq, deadline: time + UInt64.random(in: 0...8000, using: &random)))
                case 4, 5: if transports.last?.pending.isEmpty == false { transports.last?.answer() }
                case 6: transports.last?.cancelAll()
                case 7: transports.last?.onFailure?("x")
                case 8:
                    let broken = Bool.random(using: &random)
                    prepare = { $0.loginFails = broken }
                default:
                    time += 1000
                    worker.tick()
                }
                if Bool.random(using: &random) { runLater() }
                for t in transports.last.map({ [$0] }) ?? [] {
                    for entry in t.pending { sent[entry.seq, default: []].insert(transports.count) }
                }
                XCTAssertTrue(sent.values.allSatisfy { $0.count <= 2 })
                XCTAssertEqual(transports.last?.pending.contains { reports[$0.seq] != nil }, false, "reported and still sent")
            }
            worker.stop()
            XCTAssertEqual(reports.count, Int(seq))
            XCTAssertTrue(reports.values.allSatisfy { $0.count == 1 })
        }
    }

    func testCompletionErrors() {
        XCTAssertEqual(CompletionError(code: 0xE000_02F0), .stale)
        XCTAssertEqual(CompletionError(code: 0xE000_02D9), .detached)
        XCTAssertEqual(CompletionError(code: 0x1000_0003), .detached)
        XCTAssertEqual(CompletionError(code: 0xE000_02BD), .failTask)
    }
}
