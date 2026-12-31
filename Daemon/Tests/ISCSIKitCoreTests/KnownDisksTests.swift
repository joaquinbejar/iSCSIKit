import XCTest
@testable import ISCSIKitCore

final class KnownDisksTests: XCTestCase {
    func testFirstDiskIsTrustedAndAnotherWaitsForConfirmation() {
        var known = KnownDisks()
        XCTAssertTrue(known.recognize(1, at: "a"))
        XCTAssertTrue(known.recognize(1, at: "a"))
        XCTAssertFalse(known.recognize(2, at: "a"))
        XCTAssertFalse(known.recognize(2, at: "a"), "seeing it again is not a confirmation")
        XCTAssertFalse(known.recognize(3, at: "a"))
        known.confirmReplacement(at: "a")
        XCTAssertTrue(known.recognize(3, at: "a"))
        XCTAssertFalse(known.recognize(1, at: "a"))
        XCTAssertTrue(known.recognize(3, at: "a"), "the known disk is back")
        XCTAssertNil(known.disks["a"]?.replacement)
        known.confirmReplacement(at: "b")
        XCTAssertNil(known.disks["b"])
    }

    func testSizesGoWithTheirDisk() throws {
        // As written by 1.0.0.
        var known = try JSONDecoder().decode(KnownDisks.self, from: Data(#"{"disks": {"a": {"identity": 1}}}"#.utf8))
        XCTAssertFalse(known.recognize(2, size: 200, at: "a"))
        XCTAssertEqual(known.disks["a"], .init(identity: 1, replacement: 2, replacementSize: 200))
        XCTAssertTrue(known.recognize(1, size: 100, at: "a"))
        XCTAssertEqual(known.disks["a"], .init(identity: 1, size: 100), "learned when the same disk is seen again")
        XCTAssertFalse(known.recognize(2, size: 200, at: "a"))
        XCTAssertEqual(known.disks["a"], .init(identity: 1, replacement: 2, size: 100, replacementSize: 200))
        known.confirmReplacement(at: "a")
        XCTAssertEqual(known.disks["a"], .init(identity: 2, size: 200))
        XCTAssertEqual(try JSONDecoder().decode(KnownDisks.self, from: JSONEncoder().encode(known)), known)
    }

    func testKeyMatchesTheParsedURL() throws {
        let parser = try Initiator()
        for url in ["iscsi://h/iqn.2026-01.test:a/3", "iscsi://u%p/w@h:3260/iqn.2026-01.test:a/3",
                    "iscsi://[::1]:3260/iqn.2026-01.test:a/3"] {
            let parsed = try parser.parseURL(url.replacingOccurrences(of: "p/w", with: "pw"))
            XCTAssertEqual(KnownDisks.key(url: url), KnownDisks.key(target: parsed.target, lun: parsed.lun), url)
        }
        XCTAssertNil(KnownDisks.key(url: "iscsi://h/iqn.test"))
    }

    func testDamagedFileIsNotTakenForAnEmptyOne() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        XCTAssertEqual(try KnownDisks.load(from: path), KnownDisks())
        var known = KnownDisks()
        _ = known.recognize(.max, at: "a")
        try known.save(to: path)
        XCTAssertEqual(try KnownDisks.load(from: path), known)
        try Data("{".utf8).write(to: path)
        XCTAssertThrowsError(try KnownDisks.load(from: path))
    }
}
