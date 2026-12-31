import XCTest
@testable import ISCSIKitCore

final class VolumeShutdownTests: XCTestCase {
    typealias Media = VolumeShutdown.Media

    private let a = Media(disk: "disk1", name: "disk2s1", id: 11,
                          mountPoint: "/Volumes/A", readOnly: true)
    private let b = Media(disk: "disk3", name: "disk3s1", id: 31, mountPoint: "/Volumes/B")
    private let c = Media(disk: "disk3", name: "disk3s2", id: 32, mountPoint: "/Volumes/C")

    private func unmounted(_ volume: Media) -> Media {
        Media(disk: volume.disk, name: volume.name, id: volume.id)
    }

    func testBlankDiskDoesNotInvokeDiskutil() {
        let disk = Media(disk: "disk4", name: "disk4", id: 40)
        let error = VolumeShutdown.prepare(snapshot: { [disk] },
            unmount: { _, _ in XCTFail("unmount of empty disk"); return nil },
            restore: { _, _ in XCTFail("mount of empty disk"); return nil })
        XCTAssertNil(error)
    }

    func testSilentTargetIsNotAskedToUnmount() {
        let mounted = Media(target: 3, disk: "disk4", name: "disk5s1", id: 51, mountPoint: "/Volumes/E")
        let blank = Media(target: 2, disk: "disk6", name: "disk6", id: 60)
        var asked: [Set<UInt64>] = []
        let error = VolumeShutdown.prepare(snapshot: { [mounted, blank] },
            unreachable: { asked.append($0); return "silent" },
            unmount: { _, _ in XCTFail("unmount of a silent target"); return nil },
            restore: { _, _ in XCTFail(); return nil })
        XCTAssertEqual(error, "silent")
        XCTAssertEqual(asked, [[3]])
        XCTAssertNil(VolumeShutdown.prepare(snapshot: { [blank] }, unreachable: { _ in "silent" },
            unmount: { _, _ in nil }, restore: { _, _ in nil }), "nothing mounted, nothing to lose")
    }

    func testOpenRawDevicePreventsRemoval() {
        let disk = Media(disk: "disk4", name: "disk4", id: 40, openLeaf: true)
        let error = VolumeShutdown.prepare(snapshot: { [disk] },
            unmount: { _, _ in XCTFail(); return nil }, restore: { _, _ in XCTFail(); return nil })
        XCTAssertNotNil(error)
    }

    func testWholeDiskOnceForSeveralVolumesAndSynthesizedNames() {
        var state = [a, b, c]
        var calls: [String] = []
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { disk, _ in
            calls.append(disk)
            state = state.map { $0.disk == disk ? self.unmounted($0) : $0 }
            return nil
        }, restore: { _, _ in XCTFail(); return nil })
        XCTAssertNil(error)
        XCTAssertEqual(calls, ["disk1", "disk3"])
    }

    func testPartialFailureRestoresOnlyNewlyUnmountedVolumes() {
        let unused = Media(disk: "disk3", name: "disk3s3", id: 33)
        var state = [a, b, c, unused]
        var restored: [Media] = []
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { disk, _ in
            state = state.map { $0.disk == disk && $0 != self.c ? self.unmounted($0) : $0 }
            return disk == "disk3" ? "busy" : nil
        }, restore: { volume, _ in restored.append(volume); return nil }, pause: { _ in })
        XCTAssertTrue(error?.contains("busy") == true)
        XCTAssertEqual(restored, [b, a])
        XCTAssertTrue(restored.last?.readOnly == true)
    }

    func testAVolumeBusyForAMomentIsTriedAgain() {
        var state = [b, c]
        var calls = 0, pauses = 0
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { _, _ in
            calls += 1
            state = calls == 1 ? [self.unmounted(self.b), self.c] : state.map(self.unmounted)
            return calls < 2 ? "busy" : nil
        }, restore: { _, _ in XCTFail(); return nil }, pause: { _ in pauses += 1 })
        XCTAssertNil(error)
        XCTAssertEqual([calls, pauses], [2, 1])
    }

    func testAFileThatStaysOpenIsReportedWithinTheTimeLimit() {
        for (each, expected) in [(1.0, 4), (45.0, 2)] {
            var calls = 0, clock: TimeInterval = 0
            let error = VolumeShutdown.prepare(snapshot: { [self.b] }, unmount: { _, budget in
                calls += 1
                clock += min(each, budget)
                return "busy"
            }, restore: { _, _ in XCTFail(); return nil }, pause: { clock += $0 }, now: { clock })
            XCTAssertTrue(error?.contains("could not be unmounted: busy") == true)
            XCTAssertEqual(calls, expected)
            XCTAssertLessThanOrEqual(clock, 90)
        }
    }

    /// Something was mounted while we waited: that one was not asked about.
    func testNoSecondUnmountOverANewVolume() {
        var state = [b], calls = 0
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { _, _ in calls += 1; return "busy" },
            restore: { _, _ in XCTFail(); return nil }, pause: { _ in state = [self.b, self.c] })
        XCTAssertTrue(error?.contains("busy") == true)
        XCTAssertEqual(calls, 1)
    }

    func testNoRemountOfReusedDeviceName() {
        var state = [a]
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { _, _ in
            state = [Media(disk: self.a.disk, name: self.a.name, id: 99)]
            return "busy"
        }, restore: { _, _ in XCTFail(); return nil })
        XCTAssertTrue(error?.contains("changed") == true)
    }

    func testNewMountOrRawOpenBeforeWholeDiskUnmountRefusesRemoval() {
        let opened = Media(disk: c.disk, name: c.name, id: c.id, openLeaf: true)
        for extra in [c, opened] {
            var state = [b, unmounted(c)]
            let error = VolumeShutdown.prepare(snapshot: {
                defer { state = [self.b, extra] }
                return state
            }, unmount: { _, _ in XCTFail(); return nil },
               restore: { _, _ in XCTFail(); return nil })
            XCTAssertTrue(error?.contains("changed") == true)
        }
    }

    func testNoRollbackOverNewRawOpen() {
        var state = [b]
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { _, _ in
            state = [Media(disk: self.b.disk, name: self.b.name, id: self.b.id, openLeaf: true)]
            return "busy"
        }, restore: { _, _ in XCTFail(); return nil })
        XCTAssertTrue(error?.contains("skipping remount") == true)
    }

    func testFailureToReadMountTableAndRemountRaceBothRefuseRemoval() {
        let error = VolumeShutdown.prepare(snapshot: { throw CocoaError(.fileReadUnknown) },
            unmount: { _, _ in XCTFail(); return nil }, restore: { _, _ in XCTFail(); return nil })
        XCTAssertNotNil(error)
        let busy = VolumeShutdown.prepare(snapshot: { [self.a] }, unmount: { _, _ in nil },
            restore: { _, _ in XCTFail(); return nil })
        XCTAssertTrue(busy?.contains("still in use") == true)
    }

    func testSharedDeadlineIncludesSlowDiskAndRollbackIsBounded() {
        let d = Media(disk: "disk4", name: "disk4s1", id: 41, mountPoint: "/Volumes/D")
        var state = [a, b, d]
        var clock: TimeInterval = 0
        var calls: [TimeInterval] = []
        let error = VolumeShutdown.prepare(snapshot: { state }, unmount: { disk, budget in
            state = state.map { $0.disk == disk ? self.unmounted($0) : $0 }
            calls.append(budget)
            clock += budget
            return nil
        }, restore: { _, budget in
            clock += budget
            return "timeout"
        }, now: { clock })
        XCTAssertEqual(calls, [60, 30])
        XCTAssertEqual(clock, 110)
        XCTAssertTrue(error?.contains("unmount deadline") == true)
        XCTAssertTrue(error?.contains("remount deadline") == true)
    }
}
