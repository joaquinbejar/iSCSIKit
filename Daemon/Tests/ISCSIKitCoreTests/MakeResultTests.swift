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
        cdb[8] = 1
        let task = try XCTUnwrap(scsi_create_task(10, &cdb, Int32(SCSI_XFER_READ.rawValue), 512))
        defer { scsi_free_scsi_task(task) }  // also frees datain.data
        let raw = try XCTUnwrap(malloc(bytes.count)).assumingMemoryBound(to: UInt8.self)
        raw.update(from: bytes, count: bytes.count)
        task.pointee.datain.data = raw
        task.pointee.datain.size = Int32(bytes.count)
        return try body(task)
    }

    func testGoodReadReturnsData() throws {
        let bytes = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
        let result = try withReadTask(datain: bytes) {
            try Initiator.makeResult(task: $0, status: 0, direction: .read)
        }
        XCTAssertEqual(result.dataIn, Data(bytes))
        XCTAssertTrue(result.sense.isEmpty)
    }

    func testBlockReadRequiresAllBytesEvenWithoutAResidual() throws {
        for size in [1, 511, 513] {
            try withReadTask(datain: [UInt8](repeating: 1, count: size)) { task in
                for op: UInt8 in [0x08, 0x28, 0xa8, 0x88] {
                    task.pointee.cdb.0 = op
                    XCTAssertThrowsError(try Initiator.makeResult(task: task, status: 0, direction: .read))
                }
            }
        }
        try withReadTask(datain: [UInt8](repeating: 1, count: 512)) { task in
            let original = task.pointee.datain.data
            defer { task.pointee.datain.data = original }
            task.pointee.datain.data = nil
            XCTAssertThrowsError(try Initiator.makeResult(task: task, status: 0, direction: .read))
        }
    }

    func testBlockIORejectsGoodWithUnderflowOrOverflow() throws {
        try withReadTask(datain: [UInt8](repeating: 1, count: 512)) { task in
            for flag in [SCSI_RESIDUAL_UNDERFLOW, SCSI_RESIDUAL_OVERFLOW] {
                task.pointee.residual_status = flag
                task.pointee.residual = 512
                task.pointee.cdb.0 = 0x28
                XCTAssertThrowsError(try Initiator.makeResult(task: task, status: 0, direction: .read))
                for op: UInt8 in [0x0a, 0x2a, 0xaa, 0x8a] {
                    task.pointee.cdb.0 = op
                    XCTAssertThrowsError(try Initiator.makeResult(task: task, status: 0, direction: .write))
                }
            }
        }
    }

    func testInquiryCanUseLessThanTheAllocationLength() throws {
        let bytes = [UInt8](0..<64)
        let result = try withReadTask(datain: bytes) { task in
            task.pointee.cdb.0 = 0x12
            task.pointee.residual_status = SCSI_RESIDUAL_UNDERFLOW
            task.pointee.residual = 448
            return try Initiator.makeResult(task: task, status: 0, direction: .read)
        }
        XCTAssertEqual(result.dataIn, Data(bytes))
        XCTAssertEqual(result.residual, 448)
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
