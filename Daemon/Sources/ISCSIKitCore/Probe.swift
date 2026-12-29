import Foundation

/// What the app asks before adding a target: `iscsikitd probe` reads a request
/// from stdin, where passwords do not show in the process list, and answers on
/// stdout. The app compiles this file too.
public enum Probe {
    public struct Request: Codable, Equatable, Sendable {
        /// host or host:port
        public var portal: String
        /// Nil lists the targets of the portal; otherwise the LUNs of this one.
        public var target: String?
        public var username: String?
        public var mutualUsername: String?
        public var secrets = TargetSecrets()

        public init(portal: String, target: String? = nil) {
            self.portal = portal
            self.target = target
        }
    }

    public struct LUN: Codable, Equatable, Hashable, Sendable {
        public var number: Int32
        public var model: String
        public var bytes: UInt64

        public init(number: Int32, model: String, bytes: UInt64) {
            self.number = number
            self.model = model
            self.bytes = bytes
        }
    }

    public struct Reply: Codable, Equatable, Sendable {
        public var targets: [String] = []
        public var luns: [LUN] = []
        /// The target asks for a user and password, or refused the ones given.
        public var refused = false
        public var error: String?

        public init() {}
    }

    /// The last part of the IQN, which is where a NAS puts the name one gave it.
    public static func shortName(_ iqn: String) -> String {
        let own = iqn.split(separator: ":", maxSplits: 1).dropFirst().last ?? Substring(iqn)
        return String(own.split(separator: ".").last ?? own)
    }
}
