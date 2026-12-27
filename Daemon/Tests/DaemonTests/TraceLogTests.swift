import XCTest
@testable import iscsikitd

final class TraceLogTests: XCTestCase {
    func testFastRestartPreservesEarlierFileAndOneRecordPerEvent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let date = Date()
        let first = TraceLog(full: true, directory: dir, date: date)
        first.note("login failed: offline\n; next try in 1000 ms")
        first.daemon("TransportError", seq: 1, task: 3, "a\r\nb")
        first.flush()
        let second = TraceLog(full: true, directory: dir, date: date)
        second.note("daemon started")
        second.flush()

        XCTAssertLessThan(first.path, second.path)
        let text = try String(contentsOfFile: first.path, encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").count, 2)
        XCTAssertTrue(text.contains("offline\\n; next try in 1000 ms"))
        XCTAssertTrue(text.hasSuffix("a\\r\\nb\n"))
        let next = try String(contentsOfFile: second.path, encoding: .utf8)
        XCTAssertTrue(next.hasSuffix("daemon started\n"))
        XCTAssertFalse(next.contains("offline"))
    }
}
