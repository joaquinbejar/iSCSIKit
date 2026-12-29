import XCTest
@testable import ISCSIKitCore

final class ConnectionsTests: XCTestCase {
    func testASlotIsKeptWhateverTheOrder() {
        var it = Connections()
        XCTAssertEqual(it.slot(for: "a", of: 3, unavailable: []), 0)
        XCTAssertEqual(it.slot(for: "b", of: 3, unavailable: [0]), 1)
        XCTAssertEqual(it.slot(for: "b", of: 3, unavailable: []), 1)
        XCTAssertTrue(it.wants("b") && it.wants("never seen"))
        it.targets["b"]?.wanted = false
        XCTAssertEqual(it.slot(for: "b", of: 3, unavailable: [1]), 2, "taken: another one")
        XCTAssertFalse(it.wants("b"), "moving does not reconnect it")
    }

    func testAFreeSlotIsTakenFromTheRecordOnlyWhenNoneIsLeft() {
        var it = Connections()
        _ = it.slot(for: "a", of: 2, unavailable: [])
        XCTAssertEqual(it.slot(for: "b", of: 2, unavailable: []), 1)
        XCTAssertEqual(it.slot(for: "c", of: 2, unavailable: [1]), 0)
        XCTAssertNil(it.targets["a"])
        XCTAssertNil(it.slot(for: "d", of: 2, unavailable: [0, 1]))
        it.move("b", to: 0)
        XCTAssertNil(it.targets["c"], "two targets never share a slot")
    }

    func testControlRoundTripAndLimits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("c\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = Control.path(besides: dir.appendingPathComponent("targets.json"))
        XCTAssertThrowsError(try Control.send(.init(.status), to: path), "nobody there")
        try Data().write(to: path)  // what a killed daemon leaves
        let server = try Control.Server(at: path) { request in
            var target = Control.Target(key: request.target ?? "-", state: .failed, problem: "línea\nnueva")
            target.volumes = Array(repeating: "/Volumes/x", count: 2000)
            return Control.Reply(targets: [target])
        }
        let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        // A client that says nothing does not hold up the others.
        let silent = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(silent) }
        let start = Date()
        for _ in 0..<20 {
            let reply = try Control.send(.init(.connect, target: "iqn.test:a/0"), to: path)
            XCTAssertEqual(reply.targets.first?.key, "iqn.test:a/0")
            XCTAssertEqual(reply.targets.first?.problem, "línea\nnueva")
            XCTAssertEqual(reply.targets.first?.volumes.count, 2000)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        server.stop()
        XCTAssertThrowsError(try Control.send(.init(.status), to: path))
        let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "x", count: 200))
        XCTAssertThrowsError(try Control.send(.init(.status), to: long))
    }
}
