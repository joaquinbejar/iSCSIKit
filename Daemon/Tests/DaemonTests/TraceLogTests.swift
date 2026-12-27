import XCTest
@testable import iscsikitd

final class TraceLogTests: XCTestCase {
    func testConcurrentProducersWithOneFlusherKeepEverySequence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let trace = TraceLog(full: true, directory: dir)
        let flush = DispatchQueue(label: "trace.flush.test")
        let producers = 8, perProducer = 1_000
        DispatchQueue.concurrentPerform(iterations: producers) { i in
            for j in 0..<perProducer {
                trace.routine("Callback", seq: UInt64(i * perProducer + j), task: UInt64(i))
                if j % 128 == 0 { flush.async { trace.flush() } }
            }
        }
        flush.sync { trace.flush() }
        let text = try String(contentsOfFile: trace.path, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, producers * perProducer)
        let numbers = try lines.map { line in
            let seq = try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix("seq=") })
            return try XCTUnwrap(Int(seq.dropFirst(4)))
        }
        XCTAssertEqual(numbers.sorted(), Array(0..<(producers * perProducer)))
    }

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
