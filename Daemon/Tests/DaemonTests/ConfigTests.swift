import Foundation
import ISCSIKitCore
import XCTest
@testable import iscsikitd

final class ConfigTests: XCTestCase {
    private func entry(_ json: String) throws -> DaemonConfig.TargetEntry {
        try JSONDecoder().decode(DaemonConfig.self, from: Data(#"{"targets":[\#(json)]}"#.utf8)).targets[0]
    }

    func testPasswordsFromTheKeychain() throws {
        let id = UUID()
        let entry = try entry(#"{"id":"\#(id)","url":"iscsi://h/iqn.2026-01.test:a/0","username":"me","mutualUsername":"nas","secretsInKeychain":true}"#)
        let url = try entry.resolve(Initiator()) {
            XCTAssertEqual($0, id)
            return TargetSecrets(password: "one", mutualPassword: "two")
        }
        XCTAssertEqual(url.chap?.username, "me")
        XCTAssertEqual(url.chap?.password, "one")
        XCTAssertEqual(url.targetChap?.username, "nas")
        XCTAssertEqual(url.targetChap?.password, "two")
        // Never log in without the password the user set.
        XCTAssertThrowsError(try entry.resolve(Initiator()) { _ in nil })
    }

    func testFilesWrittenByHandStillWork() throws {
        let entry = try entry(#"{"url":"iscsi://me%one@h/iqn.2026-01.test:a/0","mutualUsername":"nas","mutualPassword":"two"}"#)
        let url = try entry.resolve(Initiator()) { _ in XCTFail("no need for the Keychain"); return nil }
        XCTAssertEqual(url.chap?.password, "one")
        XCTAssertEqual(url.targetChap?.password, "two")
        XCTAssertNil(entry.allowWrites)
    }
}
