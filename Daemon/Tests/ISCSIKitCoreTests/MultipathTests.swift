import Foundation
import XCTest
@testable import ISCSIKitCore

private let good = Initiator.RawResult(status: 0, dataIn: Data(), sense: Data(), residual: 0)

private final class FakePath: PathTransport, @unchecked Sendable {
    struct Failure: Error {}
    let path: Int, session: Int, ends: Bool
    var fails: () -> Bool = { false }
    var portalGroup = 0
    var pingFails = false, closed = false, prepared = false
    var pending: [(seq: UInt64, done: (Result<Initiator.RawResult, Error>) -> Void)] = []
    var onFailure: ((String) -> Void)?
    var isOverdue: (() -> Bool)?
    var unansweredPings = 0

    init(_ path: Int, _ session: Int, _ ends: Bool) { (self.path, self.session, self.ends) = (path, session, ends) }
    func login() throws { XCTFail("not in one step") }
    func prepare() throws { if fails() { throw Failure() }; prepared = true }
    func activate() throws {}
    func send(_ command: SCSICommand, completion: @escaping (Result<Initiator.RawResult, Error>) -> Void) throws {
        XCTAssertFalse(closed)
        pending.append((command.seq, completion))
    }
    func keepAlive() throws -> Bool { if pingFails { throw Failure() }; return true }
    func close() {
        closed = true
        while !pending.isEmpty { pending.removeFirst().done(.failure(Failure())) }
    }
}

/// Everything on the main queue, as on a session's queue.
final class MultipathTests: XCTestCase {
    private var time: UInt64 = 0
    private var made: [FakePath] = []
    private var down: Set<Int> = []
    private var groups: [Int: Int] = [:]
    private var working: Set<Int> = []
    private var failures: [String] = []

    private func transport(_ paths: MultipathTransport.Paths) -> MultipathTransport {
        let transport = MultipathTransport(
            paths: paths, queue: .main, now: { [unowned self] in time }, onPaths: { [unowned self] in working = $0 },
            make: { [unowned self] path, session, ends in
                let one = FakePath(path, session, ends), isDown = down.contains(path)
                one.fails = { isDown }
                one.portalGroup = groups[path] ?? 1
                made.append(one)
                return one
            })
        transport.onFailure = { [unowned self] in failures.append($0) }
        return transport
    }
    private func settle() {
        let done = expectation(description: "joined")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { DispatchQueue.main.async { done.fulfill() } }
        wait(for: [done], timeout: 5)
    }
    private func command(_ seq: UInt64, _ code: UInt8 = 0x8A) -> SCSICommand {
        SCSICommand(seq: seq, taskID: seq, targetID: 0, clientEpoch: 1, cdb: Data([code]), direction: .write,
                    transferLength: 0, payload: Data(), deadline: 60_000)
    }
    private func open(_ index: Int) -> FakePath? { made.last { $0.path == index && $0.prepared && !$0.closed } }
    private func start(_ paths: MultipathTransport.Paths) throws -> MultipathTransport {
        let all = transport(paths)
        try all.login()
        try join(all)
        XCTAssertEqual(working, [0, 1])
        return all
    }
    /// A path logs in, and then another one answers a ping.
    private func join(_ all: MultipathTransport) throws {
        try all.keepAlive()
        settle()
        try all.keepAlive()
        try all.keepAlive()
    }

    func testCommandsGoByEveryPathAndOnlyTheFirstEndsEarlierOnes() throws {
        let all = try start(.init(count: 2))
        XCTAssertEqual(made.filter(\.ends).map(\.path), [0])
        XCTAssertNotEqual(open(0)?.session, open(1)?.session, "the target would close one of them")
        for seq: UInt64 in 1...4 { try all.send(command(seq)) { _ in } }
        XCTAssertEqual(open(0)?.pending.count, 2)
        XCTAssertEqual(open(1)?.pending.count, 2)
        // The one that answers sooner takes more.
        open(1)!.pending.removeFirst().done(.success(good))
        try all.send(command(5)) { _ in }
        XCTAssertEqual(open(1)?.pending.map(\.seq).last, 5)
    }

    func testAPathWithNothingOnTheWireGoesUnnoticedAndComesBack() throws {
        let all = try start(.init(count: 2))
        time = 100_000
        open(0)!.pingFails = true
        down = [0]
        try all.keepAlive()
        XCTAssertEqual(working, [1])
        XCTAssertEqual(failures, [])
        try all.send(command(1)) { _ in }
        XCTAssertEqual(open(1)?.pending.count, 1)
        time += MultipathTransport.joinDelay
        try all.keepAlive()
        settle()
        XCTAssertEqual(working, [1], "still down")
        down = []
        time += MultipathTransport.joinDelay
        try join(all)
        XCTAssertEqual(working, [0, 1])
    }

    /// The target restarted after the first path was used and before the second
    /// logged in: what it had answered can be lost, and has to be repeated.
    func testARestartedTargetIsNotTakenForTheSame() throws {
        let all = transport(.init(count: 2))
        try all.login()
        try all.send(command(1)) { _ in }
        open(0)!.pending.removeFirst().done(.success(good))
        open(0)!.unansweredPings = 1  // it is dead, and nobody knows yet
        for _ in 0..<5 { try all.keepAlive(); settle() }
        XCTAssertEqual(working, [0], "the second one waits")
        open(0)!.onFailure?("no answer")
        XCTAssertEqual(failures, ["no answer"], "the session is lost, so the worker repeats the writes")
        all.close()
        XCTAssertTrue(made.allSatisfy(\.closed))
    }

    func testAnAnsweredCommandIsProofToo() throws {
        let all = transport(.init(count: 2))
        try all.login()
        open(0)!.unansweredPings = 1
        try all.send(command(1)) { _ in }
        try all.keepAlive()
        settle()
        open(0)!.pending.removeFirst().done(.success(good))
        XCTAssertEqual(working, [0], "it was sent before the login")
        try all.send(command(2)) { _ in }
        open(0)!.pending.removeFirst().done(.success(good))
        XCTAssertEqual(working, [0, 1])
        all.close()
    }

    /// The first session is closed while the second is still logging in.
    func testATargetWithOneSessionIsNotAskedEverySecond() throws {
        let paths = MultipathTransport.Paths(count: 2)
        var losses = 0
        time = 1_000_000
        var all = transport(paths)
        try all.login()
        for _ in 0..<600 {
            try? all.keepAlive()
            if !paths.isIdle {
                made.last { $0.ends }!.onFailure?("closed by the target")
                losses += 1
                all.close()
                settle()
                all = transport(paths)
                try all.login()
            }
            time += 1_000
        }
        XCTAssertLessThan(losses, 7)
        all.close()
    }

    /// The target may still have the write of a path that is down.
    func testWhatAPathLeftOnTheWireEndsByAnother() throws {
        let paths = MultipathTransport.Paths(count: 2)
        let all = try start(paths)
        var results = 0
        for seq: UInt64 in 1...2 { try all.send(command(seq)) { _ in results += 1 } }
        let lost = [open(0)!.session, open(1)!.session]
        open(0)!.onFailure?("cut")
        XCTAssertEqual(failures, ["cut"], "the whole session")
        all.close()
        XCTAssertEqual(results, 2)
        XCTAssertEqual(working, [])
        down = [0]
        let before = made.count
        let next = transport(paths)
        try next.login()
        let logins = made[before...]
        XCTAssertEqual(logins.map(\.path), [1, 1])
        XCTAssertEqual(Set(logins.map(\.session)), Set(lost), "each old session is replaced")
        XCTAssertEqual(logins.map(\.ends), [false, true], "and then the reset")
        XCTAssertEqual(logins.map(\.closed), [true, false])
        next.close()

        // Nothing was on the wire this time.
        let again = made.count
        try transport(paths).login()
        XCTAssertEqual(made.count, again + 1)
    }

    func testAFailedLoginTriesAnotherPathAndForgetsNothing() throws {
        let paths = MultipathTransport.Paths(count: 3)
        down = [0]
        XCTAssertThrowsError(try transport(paths).login())
        made = []
        let all = transport(paths)
        try all.login()
        XCTAssertEqual(made.map(\.path), [1, 1, 1, 1])
        XCTAssertEqual(Set(made.map(\.session)), [0, 1, 2, 3], "those of a daemon that died")
        all.close()
    }

    /// There, a login does not end the sessions of the others.
    func testAnotherPortalGroupIsNotUsed() throws {
        groups = [1: 2]
        let paths = MultipathTransport.Paths(count: 2), all = transport(paths)
        try all.login()
        try join(all)
        XCTAssertEqual(working, [0])
        all.close()
        down = [0]
        XCTAssertThrowsError(try transport(paths).login())
        XCTAssertThrowsError(try transport(paths).login(), "nor alone")
        XCTAssertEqual(made.filter { !$0.closed }.count, 0)
    }

    func testASilentPathIsLeftSoonerWhenAnotherAnswers() throws {
        let all = try start(.init(count: 2))
        open(0)!.unansweredPings = 5
        open(1)!.unansweredPings = 5
        try all.keepAlive()
        XCTAssertEqual(working, [0, 1], "nobody answers: the target can be busy")
        open(1)!.unansweredPings = 1
        try all.keepAlive()
        XCTAssertEqual(working, [1])
        all.close()
    }

    /// Some targets answer nothing else in a connection until its flush ends.
    func testASlowFlushIsNotASilentPath() throws {
        let all = try start(.init(count: 2))
        try all.send(command(1, 0x35)) { _ in }
        let busy = made.last { !$0.pending.isEmpty }!
        busy.unansweredPings = 9
        try all.keepAlive()
        XCTAssertEqual(working, [0, 1])
        busy.pending.removeFirst().done(.success(good))
        try all.keepAlive()
        XCTAssertEqual(working, [1 - busy.path], "without the flush there is no excuse")
        all.close()
    }

    /// The NAS was configured again while the daemon ran.
    func testThePortalGroupCanChange() throws {
        let paths = MultipathTransport.Paths(count: 2)
        try start(paths).close()
        groups = [0: 5, 1: 5]
        let all = transport(paths)
        try all.login()
        time += MultipathTransport.joinDelay
        try join(all)
        XCTAssertEqual(working, [0, 1])
        all.close()
    }

    /// Ordinary cuts, one after another, do not leave a good path out for minutes.
    func testAPathIsNotBlamedForTheSilenceOfAnother() throws {
        let all = try start(.init(count: 2))
        func cut(_ path: Int) throws {
            open(path)!.unansweredPings = 5
            try all.keepAlive()
            XCTAssertEqual(working, [1 - path])
            settle()
            time += MultipathTransport.joinDelay
            try join(all)
            XCTAssertEqual(working, [0, 1], "after the usual delay")
        }
        try cut(0)
        time += 1_000
        try cut(1)
        time += 1_000
        try cut(0)
        all.close()
    }

    /// What was held against a path is forgotten once both work together.
    func testABlamedPathIsForgivenAfterWorkingWithTheOther() throws {
        let all = try start(.init(count: 2))
        for _ in 0..<3 {
            open(1)!.onFailure?("closed")  // soon after its login
            settle()
            time += MultipathTransport.joinDelay
            try join(all)
            XCTAssertEqual(working, [0], "it waits longer")
            time += 3 * MultipathTransport.joinDelay
            try join(all)
            XCTAssertEqual(working, [0, 1])
            time += MultipathTransport.settled
            try all.keepAlive()
            time += 1
            try all.keepAlive()
            open(1)!.onFailure?("closed")  // long after it
            settle()
            time += MultipathTransport.joinDelay
            try join(all)
            XCTAssertEqual(working, [0, 1], "the usual delay again")
        }
        all.close()
    }

    /// It answers pings and logins, but commands run out of time there.
    func testAPathThatOnlySeemsToWorkIsAvoided() throws {
        let paths = MultipathTransport.Paths(count: 2), all = try start(paths)
        let first = paths.order[0]
        try all.send(command(1)) { _ in }
        let slow = made.last { !$0.pending.isEmpty }!.path
        XCTAssertEqual(slow, first)
        time = 60_000
        all.close()
        XCTAssertNotEqual(paths.order[0], first)
    }

    /// A target that takes one session only closes the first when another joins.
    func testAPathThatBreaksTheOthersIsTriedLessAndLess() throws {
        let paths = MultipathTransport.Paths(count: 2)
        var joins = 0
        time = 1_000_000
        var all = transport(paths)
        try all.login()
        let end = time + 24 * 3_600_000
        while time < end {
            try? all.keepAlive()
            if !paths.isIdle {
                settle()
                try? all.keepAlive()
                try? all.keepAlive()
                joins += 1
                let first = made.last { $0.ends }!
                if !first.closed { first.onFailure?("closed by the target") }
                all.close()
                all = transport(paths)
                try all.login()
            }
            time += 5_000
        }
        XCTAssertLessThan(joins, 24)
        XCTAssertGreaterThan(joins, 3)
        all.close()
    }
}
