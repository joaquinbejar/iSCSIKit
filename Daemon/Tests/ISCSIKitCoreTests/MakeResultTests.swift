import CLibISCSI
import XCTest
@testable import ISCSIKitCore

/// What `makeResult` reports for a libiscsi task in a given final state.
final class MakeResultTests: XCTestCase {
    /// A READ(10) task whose `datain` holds `bytes`, as libiscsi leaves it.
    private func withReadTask<T>(datain bytes: [UInt8],
                                 _ body: (UnsafeMutablePointer<scsi_task>) throws -> T) throws -> T {
        var cdb = [UInt8](repeating: 0, count: 10)
        cdb[0] = 0x28
        let task = try XCTUnwrap(scsi_create_task(10, &cdb, Int32(SCSI_XFER_READ.rawValue), 512))
        defer { scsi_free_scsi_task(task) }  // also frees datain.data
        let raw = try XCTUnwrap(malloc(bytes.count)).assumingMemoryBound(to: UInt8.self)
        raw.update(from: bytes, count: bytes.count)
        task.pointee.datain.data = raw
        task.pointee.datain.size = Int32(bytes.count)
        return try body(task)
    }

    func testGoodReadReturnsData() throws {
        let bytes = [UInt8](0..<64)
        let result = try withReadTask(datain: bytes) {
            try Initiator.makeResult(task: $0, status: 0, direction: .read)
        }
        XCTAssertEqual(result.dataIn, Data(bytes))
        XCTAssertTrue(result.sense.isEmpty)
    }

    func testCheckConditionReadReturnsSenseAndNoData() throws {
        // 2-byte length prefix plus fixed-format sense: MEDIUM ERROR, 11/00.
        var stored = [UInt8](repeating: 0, count: 20)
        stored[1] = 18
        stored[2] = 0x70
        stored[4] = 0x03
        stored[14] = 0x11
        let result = try withReadTask(datain: stored) { task in
            scsi_parse_sense_data(&task.pointee.sense, task.pointee.datain.data + 2)
            return try Initiator.makeResult(task: task, status: 2, direction: .read)
        }
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.dataIn.isEmpty, "sense bytes delivered as read data")
        XCTAssertEqual(result.sense[2], 0x03)
        XCTAssertEqual(result.sense[12], 0x11)
    }

    func testBusyReadReturnsNoData() throws {
        let result = try withReadTask(datain: [1, 2, 3]) {
            try Initiator.makeResult(task: $0, status: 8, direction: .read)
        }
        XCTAssertTrue(result.dataIn.isEmpty)
    }

    func testTransportSentinelThrows() throws {
        try withReadTask(datain: [1]) { task in
            XCTAssertThrowsError(try Initiator.makeResult(
                task: task, status: Int32(SCSI_STATUS_CANCELLED.rawValue), direction: .read))
        }
    }
}
