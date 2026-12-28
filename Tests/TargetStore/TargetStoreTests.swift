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
        print("TargetStore: ok")
    }
}
