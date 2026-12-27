import Foundation
import XCTest
@testable import ISCSIKitCore

final class VirtualLUNTests: XCTestCase {
    private func reportLUNs(select: UInt8 = 0, allocation: UInt8 = 64) -> Data {
        Data([0xA0, 0, select, 0, 0, 0, 0, 0, 0, allocation, 0, 0])
    }

    func testReportLUNsListsOnlyLUN0() {
        let answer = VirtualLUN.answer(lun: 0, cdb: reportLUNs(), transferLength: 64)
        XCTAssertEqual(answer?.status, 0)
        XCTAssertEqual(answer?.dataIn, Data([0, 0, 0, 8] + [UInt8](repeating: 0, count: 12)))
        XCTAssertEqual(answer?.residual, 48)
    }

    func testReportLUNsHonoursTheAllocationLength() {
        let answer = VirtualLUN.answer(lun: 0, cdb: reportLUNs(allocation: 8), transferLength: 8)
        XCTAssertEqual(answer?.dataIn, Data([0, 0, 0, 8, 0, 0, 0, 0]))
        XCTAssertEqual(answer?.residual, 0)
    }

    func testOtherLUNsDoNotExist() {
        for cdb in [Data([0x12, 0, 0, 0, 36, 0]), Data([0x2A] + [UInt8](repeating: 0, count: 9)), reportLUNs()] {
            let answer = VirtualLUN.answer(lun: 1, cdb: cdb, transferLength: 36)
            XCTAssertEqual(answer?.status, 2)
            XCTAssertEqual(answer?.sense[2], 5)
            XCTAssertEqual(answer?.sense[12], 0x25)
        }
    }

    func testTheRestReachesTheTarget() {
        XCTAssertNil(VirtualLUN.answer(lun: 0, cdb: Data([0x12, 0, 0, 0, 36, 0]), transferLength: 36))
    }

    func testOnlyLogicalUnitDesignatorsCount() {
        let unit: [UInt8] = [1, 0x03, 0, 2, 0xAA, 0xBB], port: [UInt8] = [1, 0x94, 0, 4, 0, 0, 0, 1]
        let page = Data([0, 0x83, 0, UInt8(unit.count + port.count)] + unit + port)
        XCTAssertEqual(try Initiator.logicalUnitDesignators(page), Data(unit))
        // A length running past the page is an error, not a page without names.
        XCTAssertThrowsError(try Initiator.logicalUnitDesignators(Data([0, 0x83, 0, 40, 1, 3, 0, 36, 1])))
    }
}
