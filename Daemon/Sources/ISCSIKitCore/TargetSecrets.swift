import Foundation
import Security

/// The CHAP passwords of one target.
public struct TargetSecrets: Codable, Equatable, Sendable {
    public var password: String?
    public var mutualPassword: String?

    public init(password: String? = nil, mutualPassword: String? = nil) {
        self.password = password
        self.mutualPassword = mutualPassword
    }
}

/// Keeps them in the login user's Keychain, in a group that only the app and
/// its daemon are signed for. The app compiles this file too.
public enum TargetKeychain {
    public struct Failure: Error, CustomStringConvertible {
        public let status: OSStatus
        public var description: String {
            "Keychain: " + (SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
        }
    }

    private static func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain: true,
         kSecAttrAccessGroup: "5NP3LPSUMR.com.taunais.iscsi-initiator.shared",
         kSecAttrService: "com.taunais.iscsikit.chap",
         kSecAttrAccount: id.uuidString]
    }

    public static func save(_ secrets: TargetSecrets, for id: UUID) throws {
        // Readable with the screen locked: the daemon logs in again by itself.
        let values: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode(secrets),
            kSecAttrLabel: "iSCSIKit CHAP",
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(id) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(id).merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    public static func load(_ id: UUID) throws -> TargetSecrets? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(id).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return try JSONDecoder().decode(TargetSecrets.self, from: data)
    }

    public static func delete(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
