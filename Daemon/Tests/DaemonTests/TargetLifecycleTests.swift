import CISCSIKitShared
import ISCSIKitCore
import XCTest
@testable import iscsikitd

/// The driver's rules for targets (Dext/TargetTable.h), in memory.
private final class FakeDriver: TargetDriver, @unchecked Sendable {
    var onTaskPending: ((UInt64, UInt64) -> Void)?
    let queue: DispatchQueue
    private let lock = NSLock()
    private var identities: [UInt64: UInt64] = [:]
    private var published: Set<UInt64> = []
    private var tasks: [UInt64: ISCSIKitTaskDescriptor] = [:]
    private var outcomes: [UInt64: ISCSIKitTaskResponse] = [:]
    private var seq: UInt64 = 0
    var stuck: Set<UInt64> = []

    init(queue: DispatchQueue) { self.queue = queue }
    var disks: Set<UInt64> { lock.withLock { published } }
    func leave(_ identity: UInt64, at slot: UInt64) {
        lock.withLock { identities[slot] = identity; published.insert(slot) }
    }

    func forgetDisks() { lock.withLock { published = [] } }

    func registerCallback() throws {}
    func claimTarget(_ id: UInt64, identity: UInt64) throws -> Bool {
        lock.withLock {
            if identity == 0 { return identities[id] == nil }
            if identities[id] == nil { identities[id] = identity }
            return identities[id] == identity
        }
    }
    func registerTarget(_ id: UInt64) throws {
        try lock.withLock {
            guard identities[id] != nil else { throw DextClientError.ioKit("RegisterTarget", KERN_FAILURE) }
            published.insert(id)
        }
    }
    func unregisterTarget(_ id: UInt64) throws {
        lock.withLock {
            guard !stuck.contains(id) else { return }
            identities[id] = nil
            published.remove(id)
        }
    }
    func stats() throws -> ISCSIKitStats { ISCSIKitStats() }
    func listPending(minAgeMs: UInt64) throws -> [(taskID: UInt64, ageMs: UInt64, seq: UInt64)] { [] }
    func readEvents(from index: UInt64) throws -> (events: [ISCSIKitEvent], next: UInt64, lost: UInt64) { ([], index, 0) }
    func dequeueTask(_ taskID: UInt64, seq: UInt64) throws -> (ISCSIKitTaskDescriptor, Data?) {
        lock.withLock { (tasks[seq]!, Data()) }
    }
    func completeTask(_ response: ISCSIKitTaskResponse, dataIn: Data) throws {
        lock.withLock { outcomes[response.seq] = response }
    }

    /// READ(10) of one block. Returns its number for `outcome`.
    func read(_ slot: UInt64) -> UInt64 {
        var task = ISCSIKitTaskDescriptor()
        task.targetID = slot
        task.cdbLength = 10
        task.direction = UInt8(kISCSIKitRead.rawValue)
        task.transferLength = 512
        task.deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 20_000_000_000
        withUnsafeMutableBytes(of: &task.cdb) { $0[0] = 0x28; $0[8] = 1 }
        let mine = lock.withLock { () -> UInt64 in
            seq += 1
            tasks[seq] = task
            return seq
        }
        queue.async { self.onTaskPending?(mine, mine) }
        return mine
    }
    /// Nil until it is answered. True: with the data.
    func outcome(_ seq: UInt64) -> Bool? { lock.withLock { outcomes[seq].map { $0.outcome == 0 && $0.status == 0 } } }
}

/// Targets connected and disconnected one by one, as the app asks for it,
/// against Tests/fake-target on 127.0.0.1.
final class TargetLifecycleTests: XCTestCase, @unchecked Sendable {
    private var dir: URL!
    private var driver: FakeDriver!
    private var servers: [Process] = []
    private var pump: SessionPump!  // nobody else keeps it alive
    private let lock = NSLock()
    private var busy: [UInt64: String] = [:]
    private var exits: [Int32] = []
    private var unmounted: Set<UInt64> = []
    private var inUse: Set<UInt64> = []
    private var hasSecond = false  // another volume in each disk, always mounted at first
    private var secondUnmounted = false
    private var unknownYet: Set<UInt64> = []  // macOS has not looked at these volumes

    private var config: URL { dir.appendingPathComponent("targets.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("l\(getpid())-\(Int.random(in: 0..<100_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("ISCSIKIT_TRACE_DIR", dir.path, 1)
    }

    override func tearDown() {
        lock.withLock { busy = [:] }
        // Down targets with mounted disks would refuse it.
        driver?.forgetDisks()
        if exits.isEmpty { _ = try? Control.send(.init(.stop), to: Control.path(besides: config)) }
        XCTAssertTrue(pump == nil || wait(20) { lock.withLock { !exits.isEmpty } }, "it did not stop")
        for server in servers where server.isRunning { server.terminate() }
        try? FileManager.default.removeItem(at: dir)
    }

    private func server(port: Int = 0) throws -> Int {
        let script = URL(fileURLWithPath: #filePath)
            .appendingPathComponent("../../../../Tests/fake-target/fake_target.py").standardized
        let process = Process(), log = dir.appendingPathComponent("s\(servers.count)")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--port", "\(port)"]
        process.standardOutput = try FileHandle(forWritingTo: log)
        try process.run()
        servers.append(process)
        var found: Int?
        XCTAssertTrue(wait {
            found = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").first?
                .split(separator: " ").last.flatMap { Int($0) }
            return found != nil
        })
        return try XCTUnwrap(found)
    }

    private func list(_ targets: [(name: String, port: Int)]) throws {
        let entries = targets.map { #"{"url":"iscsi://127.0.0.1:\#($0.port)/iqn.test:\#($0.name)/0"}"# }
        try Data(#"{"targets":[\#(entries.joined(separator: ","))]}"#.utf8).write(to: config)
    }

    private func start(idle: Bool = false, left: [UInt64: UInt64] = [:]) throws {
        pump = SessionPump(
            makeDriver: { [self] queue in
                driver = FakeDriver(queue: queue)
                for (slot, identity) in left { driver.leave(identity, at: slot) }
                return driver
            },
            disks: .init(snapshot: { [self] slots in
                let (unmounted, hasSecond, secondUnmounted) = lock.withLock { (self.unmounted, self.hasSecond, self.secondUnmounted) }
                return driver.disks.intersection(slots).sorted().flatMap { slot -> [VolumeShutdown.Media] in
                    let first = VolumeShutdown.Media(target: slot, disk: "disk9\(slot)", name: "disk9\(slot)s1", id: slot,
                                                     mountPoint: unmounted.contains(slot) ? nil : "/Volumes/T\(slot)")
                    return [first] + (hasSecond ? [.init(target: slot, disk: "disk9\(slot)", name: "disk9\(slot)s2", id: slot + 100,
                                                         mountPoint: secondUnmounted ? nil : "/Volumes/U\(slot)")] : [])
                }
            }, prepare: { [self] slots, unreachable in
                (driver.disks.isEmpty ? nil : unreachable(slots)) ?? lock.withLock { slots.compactMap { busy[$0] }.first }
            }, volumes: { [self] media in
                let unknownYet = lock.withLock { self.unknownYet }
                return media.filter { !unknownYet.contains($0.id) }.map { .init(id: $0.id, name: $0.name, format: "apfs", mountPoint: $0.mountPoint) }
            },
            change: { [self] volume, mount in
                usleep(300_000)
                return lock.withLock {
                    if inUse.contains(volume.id) { return "diskutil exited with status 1" }
                    if volume.id >= 100 { secondUnmounted = !mount }
                    else if mount { unmounted.remove(volume.id) } else { unmounted.insert(volume.id) }
                    return nil
                }
            }),
            limits: .init(longOutage: 2_000, settle: 1_500),
            exit: { [self] code in lock.withLock { exits.append(code) } })
        try pump.start(.file(config), idle: idle)
    }

    private func ask(_ command: Control.Request.Command, _ name: String? = nil, volume: UInt64? = nil) throws -> Control.Reply {
        try Control.send(.init(command, target: name.map { "iqn.test:\($0)/0" }, volume: volume), to: Control.path(besides: config))
    }
    private func target(_ name: String) -> Control.Target? {
        try? ask(.status).targets.first { $0.key == "iqn.test:\(name)/0" }
    }
    private func wait(_ seconds: Double = 10, _ condition: () -> Bool) -> Bool {
        let end = Date() + seconds
        while Date() < end {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }
    private func reads(_ slot: UInt64) -> Bool {
        let task = driver.read(slot)
        return wait { driver.outcome(task) != nil } && driver.outcome(task) == true
    }

    func testOneTargetGoesWithoutTheOthers() throws {
        let port = try server()
        try list([("a", port), ("b", port)])
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected && target("b")?.state == .connected })
        XCTAssertEqual(target("b")?.disk, "disk91")
        XCTAssertEqual(target("b")?.volumes, ["/Volumes/T1"])
        XCTAssertEqual(target("b")?.writable, false)

        lock.withLock { busy[0] = "a file is open" }
        _ = try ask(.disconnect, "a")
        XCTAssertTrue(wait { target("a")?.problem == "a file is open" })
        XCTAssertEqual(target("a")?.state, .connected)
        XCTAssertTrue(reads(0), "refused: it goes on working")

        lock.withLock { busy = [:] }
        _ = try ask(.disconnect, "a")
        XCTAssertTrue(wait { target("a")?.state == .disconnected })
        XCTAssertEqual(driver.disks, [1])
        XCTAssertTrue(reads(1))
        XCTAssertEqual(driver.read(0), 3)
        XCTAssertTrue(wait { driver.outcome(3) == false }, "a late task still gets an answer")
        XCTAssertFalse(try Connections.load(from: Connections.path(besides: config)).wants("iqn.test:a/0"))

        // The list can change meanwhile, and slots do not move with it.
        try list([("c", port), ("b", port), ("a", port)])
        _ = try ask(.connect, "a")
        _ = try ask(.connect, "c")
        XCTAssertTrue(wait { target("a")?.state == .connected && target("c")?.state == .connected })
        XCTAssertEqual(target("a")?.disk, "disk90")
        XCTAssertEqual(target("c")?.disk, "disk92")
        XCTAssertEqual(try ask(.connect, "zz").error, "that target is not in the list")
    }

    func testOneThatFailsDoesNotStopTheRestAndComesBack() throws {
        let port = try server(), other = try server()
        servers[1].terminate()
        servers[1].waitUntilExit()
        try list([("down", other), ("up", port)])
        try start()
        XCTAssertTrue(wait { target("up")?.state == .connected && target("down")?.state == .failed })
        XCTAssertNotNil(target("down")?.problem)
        XCTAssertEqual(driver.disks, [1])
        _ = try server(port: other)
        XCTAssertTrue(wait(20) { target("down")?.state == .connected }, "tried again by itself")
        XCTAssertTrue(reads(0) && reads(1))
    }

    func testStatusSaysWhenItIsReconnectingAndAMountedDiskIsNotDropped() throws {
        let port = try server()
        try list([("a", port)])
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected })
        servers[0].terminate()
        servers[0].waitUntilExit()
        XCTAssertTrue(wait { target("a")?.state == .reconnecting })
        _ = try ask(.disconnect, "a")
        XCTAssertTrue(wait(15) { target("a")?.problem?.contains("does not answer") == true })
        XCTAssertEqual(driver.disks, [0])
        let waiting = driver.read(0)
        _ = try server(port: port)
        XCTAssertTrue(wait(20) { target("a")?.state == .connected && driver.outcome(waiting) == true })
        let activity = try XCTUnwrap(target("a")?.activity)
        XCTAssertEqual(activity.reconnections, 1, "however many logins it took")
        XCTAssertGreaterThan(try XCTUnwrap(activity.response), 0.1, "the time without a session counts")
    }

    /// Two addresses of one target, which a relay for each can cut.
    func testTwoPathsAndOneIsLost() throws {
        let port = try server()
        let relays = try (0..<2).map { _ in try relay(to: port) }
        try Data(#"""
            {"targets":[{"url":"iscsi://127.0.0.1:\#(relays[0].port)/iqn.test:a/0","interface":"lo0",
                         "paths":[{"address":"127.0.0.1:\#(relays[1].port)","interface":"lo0"},
                                  {"address":"127.0.0.1:\#(port)","interface":"none9"}]}]}
            """#.utf8).write(to: config)
        try start()
        XCTAssertTrue(wait { target("a")?.paths == [true, true, false] }, "\(String(describing: target("a")))")
        for _ in 0..<20 { XCTAssertTrue(reads(0)) }
        XCTAssertEqual(target("a")?.activity?.reconnections, 0)
        relays[0].process.terminate()
        XCTAssertTrue(wait { target("a")?.paths == [false, true, false] })
        XCTAssertTrue(reads(0))
        XCTAssertEqual(target("a")?.state, .connected)
        XCTAssertEqual(target("a")?.activity?.reconnections, 0, "nothing was on the wire")
        let waiting = (0..<30).map { _ in driver.read(0) }
        relays[1].process.terminate()
        XCTAssertTrue(wait { target("a")?.state == .reconnecting })
        _ = try relay(to: port, from: relays[0].port)
        XCTAssertTrue(wait(20) { target("a")?.paths?[0] == true })
        XCTAssertTrue(wait(20) { waiting.allSatisfy { driver.outcome($0) == true } })
        XCTAssertTrue(reads(0))
    }

    func testAnInterfaceThatIsNotThere() throws {
        try Data(#"{"targets":[{"url":"iscsi://127.0.0.1:\#(try server())/iqn.test:a/0","interface":"none9"}]}"#.utf8)
            .write(to: config)
        try start()
        XCTAssertTrue(wait { target("a")?.problem?.contains("interface") == true }, "\(String(describing: target("a")))")
    }

    private func relay(to port: Int, from own: Int = 0) throws -> (process: Process, port: Int) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", """
            import socket, threading
            l = socket.create_server(("127.0.0.1", \(own))); print(l.getsockname()[1])
            def copy(a, b):
                try:
                    while data := a.recv(65536): b.sendall(data)
                except OSError: pass
                for s in (a, b):
                    try: s.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
            while True:
                a, _ = l.accept(); b = socket.create_connection(("127.0.0.1", \(port)))
                for pair in ((a, b), (b, a)): threading.Thread(target=copy, args=pair, daemon=True).start()
            """]
        process.standardOutput = output
        try process.run()
        servers.append(process)
        let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        return (process, try XCTUnwrap(Int(text.trimmingCharacters(in: .whitespacesAndNewlines))))
    }

    func testADiskThatMacOSGaveUpOnComesBack() throws {
        let port = try server()
        try list([("a", port)])
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected })
        let since = try XCTUnwrap(target("a")?.activity?.since)
        // Unmounted by the user: it stays so.
        lock.withLock { unmounted = [0] }
        XCTAssertFalse(wait(3) { target("a")?.state != .connected })
        lock.withLock { unmounted = [] }
        /// The connection after an outage: the same one, or a new one.
        func outage(_ seconds: Double, lost: Bool) throws -> Date? {
            servers.last!.terminate()
            servers.last!.waitUntilExit()
            XCTAssertTrue(wait { target("a")?.state == .reconnecting })
            sleep(UInt32(seconds))
            if lost { lock.withLock { unmounted = [0] } }
            _ = try server(port: port)
            XCTAssertTrue(wait(20) { target("a")?.state == .connected })
            _ = wait(5) { target("a")?.activity?.since != since }
            lock.withLock { unmounted = [] }
            XCTAssertTrue(wait(20) { target("a")?.state == .connected })
            return target("a")?.activity?.since
        }
        XCTAssertEqual(try outage(3, lost: false), since, "the volume is still there")
        XCTAssertNotEqual(try outage(3, lost: true), since)
        XCTAssertTrue(reads(0))
        XCTAssertEqual(driver.disks, [0])
    }

    func testActivityCountsWhatReachedTheTarget() throws {
        try list([("a", try server())])
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected })
        let before = try XCTUnwrap(target("a")?.activity)
        XCTAssertEqual(before.read.bytes, 0)
        XCTAssertTrue(reads(0) && reads(0))
        let after = try XCTUnwrap(target("a")?.activity)
        XCTAssertEqual(after.read.commands, 2)
        XCTAssertEqual(after.read.bytes, 1024)
        XCTAssertEqual(after.write, before.write)
        XCTAssertEqual(after.failures, 0)
        XCTAssertGreaterThan(try XCTUnwrap(Control.Speed(from: before, to: after)).read, 0)

        _ = try ask(.disconnect, "a")
        XCTAssertTrue(wait { target("a")?.state == .disconnected })
        XCTAssertNil(target("a")?.activity)
        _ = try ask(.connect, "a")
        XCTAssertTrue(wait { target("a")?.state == .connected })
        let again = try XCTUnwrap(target("a")?.activity)
        XCTAssertEqual(again.read.bytes, 0)
        XCTAssertNil(Control.Speed(from: after, to: again), "another connection")
    }

    func testIdleConnectsNothingUntilAsked() throws {
        let port = try server()
        try list([("a", port), ("b", port)])
        try start(idle: true)
        XCTAssertEqual(target("a")?.state, .disconnected)
        _ = try ask(.connect, "b")
        XCTAssertTrue(wait { target("b")?.state == .connected })
        XCTAssertEqual(target("a")?.state, .disconnected)
        XCTAssertEqual(driver.disks, [1])
    }

    func testWhatTheUserDisconnectedStaysSoAtTheNextStart() throws {
        let port = try server()
        try list([("a", port), ("b", port)])
        var record = Connections()
        record.move("iqn.test:a/0", to: 5)
        record.targets["iqn.test:a/0"]?.wanted = false
        try record.save(to: Connections.path(besides: config))
        try start()
        XCTAssertTrue(wait { target("b")?.state == .connected })
        XCTAssertEqual(target("a")?.state, .disconnected)
        _ = try ask(.connect)
        XCTAssertTrue(wait { target("a")?.state == .connected })
        XCTAssertEqual(target("a")?.disk, "disk95")
    }

    func testOneVolumeGoesAndComesBackWithoutTheOther() throws {
        let port = try server()
        try list([("a", port)])
        lock.withLock { hasSecond = true }
        try start()
        XCTAssertTrue(wait { target("a")?.allVolumes?.count == 2 })
        let since = target("a")?.activity?.since
        func point(_ id: UInt64) -> String? { target("a")?.allVolumes?.first { $0.id == id }?.mountPoint }
        func settled() -> Bool { wait { target("a").map { $0.changingVolume == nil } ?? false } }

        XCTAssertEqual(try ask(.unmount, "a", volume: 0).targets.first?.changingVolume, 0)
        _ = try ask(.unmount, "a", volume: 100)  // one at a time: this one is ignored
        XCTAssertTrue(settled())
        XCTAssertNil(point(0))
        XCTAssertEqual(point(100), "/Volumes/U0")
        XCTAssertTrue(reads(0))
        _ = try ask(.mount, "a", volume: 0)
        XCTAssertTrue(settled())
        XCTAssertEqual(point(0), "/Volumes/T0")
        XCTAssertEqual(target("a")?.activity?.since, since, "the same connection")

        lock.withLock { inUse = [0] }
        _ = try ask(.unmount, "a", volume: 0)
        XCTAssertTrue(settled())
        XCTAssertEqual(target("a")?.volumeProblem, "A file or program is using the volume. Close it and try again.")
        XCTAssertTrue(point(0) != nil && point(100) != nil && target("a")?.state == .connected)
        _ = try ask(.unmount, "a", volume: 7)
        XCTAssertTrue(settled())
        XCTAssertEqual(target("a")?.volumeProblem, "That volume is no longer there.")

        // Ejected by somebody else: nothing to do, and no complaint.
        lock.withLock { (inUse, secondUnmounted) = ([], true) }
        XCTAssertTrue(wait { point(100) == nil })
        _ = try ask(.unmount, "a", volume: 100)
        XCTAssertTrue(settled())
        XCTAssertNil(target("a")?.volumeProblem)

        // Disconnecting waits for the volume.
        _ = try ask(.mount, "a", volume: 100)
        _ = try ask(.disconnect, "a")
        XCTAssertTrue(wait { target("a")?.state == .disconnected })
        XCTAssertEqual(lock.withLock { secondUnmounted }, false, "it was mounted before the disk went")
        XCTAssertEqual(driver.disks, [])
    }

    func testAVolumeThatMacOSKnowsLaterIsListed() throws {
        try list([("a", server())])
        lock.withLock { (unmounted, unknownYet) = ([0], [0]) }
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected && driver.disks == [0] })
        XCTAssertEqual(target("a")?.allVolumes, [])
        lock.withLock { unknownYet = [] }  // nothing else changes in the disk
        XCTAssertTrue(wait { target("a")?.allVolumes?.count == 1 })
    }

    func testTheSettingForTheLoginWinsOverHowItWasLeft() throws {
        let port = try server()
        try list([("a", port), ("b", port), ("c", port)])
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        var entries = try XCTUnwrap(root["targets"] as? [[String: Any]])
        entries[0]["connectsAtLogin"] = true
        entries[1]["connectsAtLogin"] = false
        root["targets"] = entries
        try JSONSerialization.data(withJSONObject: root).write(to: config)
        var record = Connections()
        for (slot, name) in ["a", "b", "c"].enumerated() { record.move("iqn.test:\(name)/0", to: UInt64(slot)) }
        record.targets["iqn.test:a/0"]?.wanted = false
        record.targets["iqn.test:c/0"]?.wanted = false
        try record.save(to: Connections.path(besides: config))
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected })
        XCTAssertEqual(target("b")?.state, .disconnected)
        XCTAssertEqual(target("c")?.state, .disconnected, "no setting: as it was left")
        _ = try ask(.connect, "b")
        XCTAssertTrue(wait { target("b")?.state == .connected }, "by hand it connects")
    }

    /// The daemon was killed: its disks are still there, perhaps mounted.
    func testDisksOfAKilledDaemonGoOnInTheirSlot() throws {
        let port = try server()
        try list([("a", port), ("b", port)])
        var known = KnownDisks()
        _ = known.recognize(try identity("a", port), at: "iqn.test:a/0")
        try known.save(to: KnownDisks.path(besides: config))
        servers[0].terminate()
        servers[0].waitUntilExit()
        // No record of slots, the target down, and one disk that is nobody's.
        try start(idle: true, left: [3: try XCTUnwrap(known.disks["iqn.test:a/0"]).identity, 7: 99])
        XCTAssertEqual(driver.disks, [3, 7], "in use, so it stays")
        XCTAssertEqual(target("a")?.state, .reconnecting)
        let waiting = driver.read(3)
        usleep(300_000)
        XCTAssertNil(driver.outcome(waiting), "its I/O waits for the login")
        _ = try server(port: port)
        XCTAssertTrue(wait(20) { driver.outcome(waiting) == true })
        XCTAssertEqual(target("a")?.state, .connected)
        _ = try ask(.connect, "b")
        XCTAssertTrue(wait { target("b")?.state == .connected })
        XCTAssertEqual(driver.disks, [1, 3, 7])
    }

    func testStopRefusesWithDisksInUseAndSaysWhy() throws {
        let port = try server()
        try list([("a", port)])
        try start()
        XCTAssertTrue(wait { target("a")?.state == .connected })
        lock.withLock { busy[0] = "a file is open" }
        _ = try ask(.stop)
        XCTAssertTrue(wait { (try? ask(.status))?.error == "a file is open" })
        XCTAssertTrue(reads(0))
        lock.withLock { busy = [:] }
        _ = try ask(.stop)
        XCTAssertTrue(wait { lock.withLock { exits } == [0] })
        XCTAssertEqual(driver.disks, [])
        XCTAssertThrowsError(try ask(.status))
    }

    private func identity(_ name: String, _ port: Int) throws -> UInt64 {
        let initiator = try Initiator()
        let url = try initiator.parseURL("iscsi://127.0.0.1:\(port)/iqn.test:\(name)/0")
        try initiator.connect(to: url)
        defer { initiator.disconnect() }
        return try initiator.identity(of: url, capacity: try initiator.readCapacity(lun: 0))
    }
}
