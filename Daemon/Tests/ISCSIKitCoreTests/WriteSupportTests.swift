import Foundation
import XCTest
@testable import ISCSIKitCore

final class WriteSupportTests: XCTestCase {
    private func supported(_ major: Int, _ minor: Int, _ patch: Int = 0) -> Bool {
        ReadOnlyPolicy.writesSupported(on: OperatingSystemVersion(
            majorVersion: major, minorVersion: minor, patchVersion: patch))
    }

    func testRefusedBeforeSoftwareIO() {
        for (major, minor, patch) in [(10, 16, 0), (15, 0, 0), (26, 9, 9), (27, 0, 0), (27, 2, 9)] {
            XCTAssertFalse(supported(major, minor, patch), "\(major).\(minor).\(patch)")
        }
    }

    func testAllowedFromSoftwareIO() {
        for (major, minor, patch) in [(27, 3, 0), (27, 3, 1), (27, 10, 0), (28, 0, 0)] {
            XCTAssertTrue(supported(major, minor, patch), "\(major).\(minor).\(patch)")
        }
    }
}
