import Foundation

/// Never touches the real configuration.
@main
struct TargetStoreTests {
    @MainActor static func main() throws {
        func address(_ url: String) -> String { ISCSITarget(name: "t", url: url).displayAddress }
        let plain = "iscsi://host:3260/iqn.test:t/0"
        precondition(address(plain) == plain)
        for login in ["user", "user%secret", "user%se/cr@et"] {
            precondition(address("iscsi://\(login)@host:3260/iqn.test:t/0") == plain)
        }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        TargetStore.restrictAccess(to: file)  // missing: nothing to do
        precondition(!FileManager.default.fileExists(atPath: file.path))
        try Data("x".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        TargetStore.restrictAccess(to: file)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        precondition(mode == 0o600)

        try secretsMoveOnce()
        try secretsStayWhenTheKeychainFails()
        try addWriteAndRemove()
        try replacedDisk()
        print("TargetStore: ok")
    }

    static func check(_ ok: @autoclosure () throws -> Bool, line: UInt = #line) rethrows {
        let ok = try ok()
        precondition(ok, "line \(line)")
    }

    @MainActor final class Fixture {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("targets.json")
        let suite = "iscsikit-test-\(UUID().uuidString)"
        let defaults: UserDefaults
        final class Box: @unchecked Sendable { var items: [UUID: TargetSecrets] = [:]; var fails = false }
        let keychain = Box()

        init() { defaults = UserDefaults(suiteName: suite)! }
        func store() -> TargetStore {
            let box = keychain
            return TargetStore(path: path, defaults: defaults, secrets: SecretStore(
                save: { if box.fails { throw CocoaError(.fileWriteUnknown) }; box.items[$1] = $0 },
                load: { box.items[$0] }, delete: { box.items[$0] = nil }))
        }
        func write(_ list: [ISCSITarget], config: String) throws {
            defaults.set(try JSONEncoder().encode(list), forKey: "targets")
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(config.utf8).write(to: path)
        }
        func config() throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
        }
        /// Everything on disk, to look for a password in it.
        func text() throws -> String {
            try String(contentsOf: path, encoding: .utf8)
                + String(decoding: defaults.data(forKey: "targets") ?? Data(), as: UTF8.self)
        }
        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: path.deletingLastPathComponent())
        }
    }

    static let config = #"""
        {"allowWrites": true, "traceTasks": true, "targets": [
          {"name": "a", "url": "iscsi://me%s3%cret@host/iqn.test:a/0", "mutualUsername": "nas", "mutualPassword": "m1rror"},
          {"name": "by hand", "url": "iscsi://x%handmade@host/iqn.test:b/1"}]}
        """#
    static let old = ISCSITarget(name: "a", url: "iscsi://me%s3%cret@host/iqn.test:a/0",
                                 mutualUsername: "nas", mutualPassword: "m1rror")

    @MainActor static func secretsMoveOnce() throws {
        let f = Fixture(); defer { f.clean() }
        try f.write([old], config: config)
        let store = f.store()
        precondition(store.problem == nil)
        precondition(f.keychain.items == [old.id: TargetSecrets(password: "s3%cret", mutualPassword: "m1rror")])
        let text = try f.text()
        precondition(!text.contains("s3%cret") && !text.contains("m1rror"))
        precondition(text.contains("handmade"), "an entry the app does not know is left alone")
        let root = try f.config(), entry = (root["targets"] as! [[String: Any]])[0]
        precondition(root["allowWrites"] as? Bool == true && root["traceTasks"] as? Bool == true)
        precondition(entry["url"] as? String == "iscsi://host/iqn.test:a/0" && entry["username"] as? String == "me")
        precondition(entry["id"] as? String == old.id.uuidString && entry["secretsInKeychain"] as? Bool == true)
        precondition(entry["allowWrites"] == nil && store.allowsWrites(store.targets[0]), "still writable")
        let before = try Data(contentsOf: f.path)
        _ = f.store()
        try check(Data(contentsOf: f.path) == before)
    }

    @MainActor static func secretsStayWhenTheKeychainFails() throws {
        let f = Fixture(); defer { f.clean() }
        try f.write([old], config: config)
        f.keychain.fails = true
        let store = f.store()
        precondition(store.problem != nil && store.targets == [old])
        try check(String(contentsOf: f.path, encoding: .utf8) == config)
        precondition(!store.add(name: "n", url: "iscsi://host/iqn.test:n/0", username: "u", password: "p"))
        precondition(store.targets == [old])
    }

    @MainActor static func addWriteAndRemove() throws {
        let f = Fixture(); defer { f.clean() }
        try f.write([], config: #"{"allowWrites": true, "targets": []}"#)
        let store = f.store()
        precondition(store.add(name: "n", url: "iscsi://typed%inurl@host/iqn.test:n/0"))
        let target = store.targets[0]
        precondition(f.keychain.items[target.id]?.password == "inurl" && target.username == "typed")
        try check(!f.text().contains("inurl"))
        precondition(!store.allowsWrites(target), "a new target starts read only")
        store.setAllowsWrites(true, for: target)
        try check((f.config()["targets"] as! [[String: Any]])[0]["allowWrites"] as? Bool == true)
        store.setInterface("en0", for: target)
        store.setPaths([.init(address: "10.0.0.2:3261", interface: "en1"), .init(address: "nas.local")], for: target)
        let entry = try (f.config()["targets"] as! [[String: Any]])[0]
        precondition(entry["interface"] as? String == "en0" && store.targets[0].portal == "host")
        precondition((entry["paths"] as! [[String: String]]) == [["address": "10.0.0.2:3261", "interface": "en1"], ["address": "nas.local"]])
        store.setPaths([], for: target)
        store.setInterface(nil, for: target)
        let plain = try (f.config()["targets"] as! [[String: Any]])[0]
        precondition(plain["paths"] == nil && plain["interface"] == nil)
        store.remove(target)
        precondition(f.keychain.items.isEmpty && store.targets.isEmpty)
    }

    @MainActor static func replacedDisk() throws {
        let f = Fixture(); defer { f.clean() }
        try f.write([ISCSITarget(name: "a", url: "iscsi://host:3260/iqn.test:a/2")], config: #"{"targets": []}"#)
        let store = f.store(), disks = KnownDisks.path(besides: f.path)
        precondition(!store.isReplaced(store.targets[0]))
        var known = KnownDisks()
        precondition(known.recognize(1, at: "iqn.test:a/2") && !known.recognize(2, at: "iqn.test:a/2"))
        try known.save(to: disks)
        store.reloadKnownDisks()
        precondition(store.isReplaced(store.targets[0]))
        store.confirmReplacement(store.targets[0])
        precondition(!store.isReplaced(store.targets[0]))
        try check(KnownDisks.load(from: disks).disks["iqn.test:a/2"] == .init(identity: 2, replacement: nil))
    }
}
