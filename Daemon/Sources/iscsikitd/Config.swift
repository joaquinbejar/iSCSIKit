import Foundation
import ISCSIKitCore

/// On-disk daemon configuration, shared with the app: the app's Targets panel
/// writes this file, `iscsikitd serve --config` reads it. Living in
/// Application Support (not the plist) is what lets a static launchd job
/// serve a user-editable target list.
struct DaemonConfig: Codable {
    struct TargetEntry: Codable {
        var name: String?
        var url: String
        /// Mutual CHAP: what the target must prove to us.
        var mutualUsername: String?
        var mutualPassword: String?
        /// Written by the app. The passwords are then in the Keychain under
        /// `id`, and `username` is the CHAP user, with no login in the URL.
        var id: UUID?
        var username: String?
        var secretsInKeychain: Bool?
        /// Overrides the file's own `allowWrites` for this target.
        var allowWrites: Bool?
        /// Whether it connects when the daemon starts. Nil: as the user left it.
        var connectsAtLogin: Bool?
        /// The interface of this Mac for the address in `url`.
        var interface: String?
        /// Other ways to the same LUN, used at the same time.
        var paths: [NetworkPath]?

        /// Every way to the LUN; the one in `url` goes first.
        func resolveAll(_ parser: Initiator) throws -> [Initiator.TargetURL] {
            let main = try resolve(parser)
            return [main] + (paths ?? []).prefix(MultipathTransport.maxPaths - 1).map(main.through)
        }

        func resolve(_ parser: Initiator, keychain: (UUID) throws -> TargetSecrets? = TargetKeychain.load)
        throws -> Initiator.TargetURL {
            var result = try parser.parseURL(url)
            result.interface = interface
            var secrets = TargetSecrets(mutualPassword: mutualPassword)
            if secretsInKeychain == true {
                guard let id, let stored = try keychain(id) else {
                    throw ISCSIError.libiscsi("Its password is not in the Keychain. Remove the target and add it again.")
                }
                secrets = stored
            }
            if let username, let password = secrets.password {
                result = result.withCHAP(CHAPCredentials(username: username, password: password))
            }
            if let mutualUsername, let password = secrets.mutualPassword {
                result = result.withMutualCHAP(CHAPCredentials(username: mutualUsername, password: password))
            }
            return result
        }
    }

    var targets: [TargetEntry]

    /// Lets medium-modifying commands through to the target. Absent or false
    /// means the read-only policy stays on, which is the only safe default
    /// while the write path is being validated: a write that reached the LUN
    /// with a zeroed payload would corrupt it. Ignored before macOS 27.3.
    /// Applies to the targets that do not have their own setting.
    var allowWrites: Bool?

    /// Logs every command with its decoded LBA and the status the target
    /// returned. Noisy, so it is opt-in; indispensable when diagnosing which
    /// command in a sequence actually fails.
    var traceTasks: Bool?

    static var defaultPath: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iSCSIKit/targets.json")
    }

    static func load(from path: URL = defaultPath) throws -> DaemonConfig {
        let data = try Data(contentsOf: path)
        return try JSONDecoder().decode(DaemonConfig.self, from: data)
    }
}
