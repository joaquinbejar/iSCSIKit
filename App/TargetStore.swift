import Foundation

struct ISCSITarget: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var url: String  // iscsi://host[:port]/target-iqn/lun
    var username: String?
    var mutualUsername: String?
    /// Only in lists saved before 0.3.0, or when the Keychain refused it.
    var mutualPassword: String?
    var secretsInKeychain: Bool?
    /// nil: as the daemon config says for every target.
    var allowWrites: Bool?
    /// With "Connect at login" on. Nil: as the user left it.
    var connectsAtLogin: Bool?
    /// The interface of this Mac for the address in `url`. Nil: macOS chooses.
    var interface: String?
    /// Other ways to the same LUN.
    var paths: [NetworkPath]?

    /// The address of the NAS.
    var portal: String {
        String(displayAddress.dropFirst("iscsi://".count).prefix { $0 != "/" })
    }

    /// The URL without the CHAP user and password. A password may contain any
    /// character, "/" included, and an IQN never contains "@".
    var displayAddress: String {
        guard let at = url.lastIndex(of: "@") else { return url }
        return "iscsi://" + url[url.index(after: at)...]
    }

    /// Takes the login out of the URL and returns the passwords, or nil if
    /// there are none here.
    mutating func extractSecrets() -> TargetSecrets? {
        var secrets = TargetSecrets(mutualPassword: mutualPassword)
        if let at = url.lastIndex(of: "@"), url.hasPrefix("iscsi://") {
            let login = url[url.index(url.startIndex, offsetBy: 8)..<at]
                .split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            username = String(login[0])
            if login.count == 2 { secrets.password = String(login[1]) }
            url = displayAddress
        }
        mutualPassword = nil
        return secrets == TargetSecrets() ? nil : secrets
    }
}

/// Where the passwords go. The tests use another one.
struct SecretStore {
    var save: (TargetSecrets, UUID) throws -> Void = TargetKeychain.save
    var load: (UUID) throws -> TargetSecrets? = TargetKeychain.load
    var delete: (UUID) throws -> Void = TargetKeychain.delete
}

/// Persists the configured targets as the daemon's config file
/// (~/Library/Application Support/iSCSIKit/targets.json), so the app's list
/// and `iscsikitd serve --config` — including the launchd agent — always see
/// the same targets. Passwords go to the Keychain.
@MainActor
final class TargetStore: ObservableObject {
    static var configPath: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iSCSIKit/targets.json")
    }

    @Published private(set) var targets: [ISCSITarget]
    @Published private(set) var knownDisks = KnownDisks()
    @Published var problem: String?

    private let path: URL
    private let defaults: UserDefaults
    private let secrets: SecretStore

    init(path: URL = TargetStore.configPath, defaults: UserDefaults = .standard,
         secrets: SecretStore = SecretStore()) {
        self.path = path
        self.defaults = defaults
        self.secrets = secrets
        // The daemon config is the source of truth; UserDefaults keeps the
        // display names and ids that the JSON schema doesn't carry.
        if let data = defaults.data(forKey: "targets"),
           let decoded = try? JSONDecoder().decode([ISCSITarget].self, from: data) {
            targets = decoded
        } else {
            targets = []
        }
        // No save() here: launching the app must not rewrite a daemon config
        // edited outside the UI. Only passwords are moved out of it.
        Self.restrictAccess(to: path)
        moveSecretsToKeychain()
        reloadKnownDisks()
    }

    /// False, with `problem` set, when the passwords could not be stored.
    func add(name: String, url: String, username: String = "", password: String = "",
             mutualUsername: String = "", mutualPassword: String = "") -> Bool {
        var target = ISCSITarget(name: name, url: url, allowWrites: false)
        var found = target.extractSecrets() ?? TargetSecrets()
        if !username.isEmpty {
            target.username = username
            found.password = password
        }
        if !mutualUsername.isEmpty {
            target.mutualUsername = mutualUsername
            found.mutualPassword = mutualPassword
        }
        if found != TargetSecrets() {
            do { try secrets.save(found, target.id) } catch {
                problem = String(localized: "The target was not added because its password could not be stored. \(String(describing: error))")
                return false
            }
            target.secretsInKeychain = true
        }
        problem = nil
        targets.append(target)
        save()
        return true
    }

    func remove(_ target: ISCSITarget) {
        targets.removeAll { $0.id == target.id }
        save()
        guard target.secretsInKeychain == true else { return }
        do { try secrets.delete(target.id) } catch {
            problem = String(localized: "The password of \(target.name) is still in the Keychain. \(String(describing: error))")
        }
    }

    // MARK: - Editing

    /// Two LUNs of a target start with the same name: the address tells them apart.
    func title(_ target: ISCSITarget) -> String {
        guard targets.contains(where: { $0.id != target.id && $0.name == target.name }) else { return target.name }
        return "\(target.name) (\(target.displayAddress.replacingOccurrences(of: "iscsi://", with: "")))"
    }

    /// The list as a tree: a NAS, its targets and their LUNs. Other paths to a
    /// LUN belong to it, so they add nothing here.
    struct Server: Identifiable {
        struct Group: Identifiable {
            let id: String  // IQN
            var disks: [ISCSITarget]
        }
        let id: String  // address without the port
        var groups: [Group]
    }

    var servers: [Server] {
        var result: [Server] = []
        for target in targets {
            let host = target.portal.replacing(/:\d+$/, with: "").lowercased()
            let iqn = target.displayAddress.split(separator: "/").dropFirst(2).first.map(String.init) ?? ""
            let server = result.firstIndex { $0.id == host } ?? result.endIndex
            if server == result.endIndex { result.append(Server(id: host, groups: [])) }
            if let group = result[server].groups.firstIndex(where: { $0.id == iqn }) {
                result[server].groups[group].disks.append(target)
            } else {
                result[server].groups.append(.init(id: iqn, disks: [target]))
            }
        }
        return result
    }

    struct Login: Equatable {
        var username = "", password = "", mutualUsername = "", mutualPassword = ""
    }

    func isListed(_ url: String, except target: ISCSITarget? = nil) -> Bool {
        guard let key = KnownDisks.key(url: url) else { return false }
        return targets.contains { $0.id != target?.id && KnownDisks.key(url: $0.url) == key }
    }

    /// `login` nil: the saved one stays. At another address the disk is read only
    /// again, and a saved password is never sent there. False, with `problem` set
    /// and nothing changed, if it could not be saved.
    func update(_ target: ISCSITarget, name: String, url: String, login: Login?) -> Bool {
        guard let index = targets.firstIndex(where: { $0.id == target.id }) else { return false }
        let old = targets[index]
        let moved = url != old.url
        guard !isListed(url, except: target) else {
            problem = String(localized: "This LUN is already in your list.")
            return false
        }
        guard !moved || login != nil || old.username == nil && old.mutualUsername == nil else {
            problem = String(localized: "Enter the user and password again: the address is another one.")
            return false
        }
        var new = old
        (new.name, new.url) = (name, url)
        if moved { new.allowWrites = false }
        var before: TargetSecrets?
        var replaced = false
        do {
            if let login {
                if old.secretsInKeychain == true { before = try secrets.load(old.id) }
                new.username = login.username.isEmpty ? nil : login.username
                new.mutualUsername = login.mutualUsername.isEmpty ? nil : login.mutualUsername
                let wanted = TargetSecrets(password: new.username == nil ? nil : login.password,
                                           mutualPassword: new.mutualUsername == nil ? nil : login.mutualPassword)
                new.secretsInKeychain = wanted == TargetSecrets() ? nil : true
                if wanted != TargetSecrets() {
                    replaced = true
                    try secrets.save(wanted, old.id)
                }
            }
            targets[index] = new
            try writeTargets()
        } catch {
            targets[index] = old
            if replaced {
                if let before { try? secrets.save(before, old.id) } else { try? secrets.delete(old.id) }
            }
            problem = String(localized: "The changes were not saved. \(error.localizedDescription)")
            return false
        }
        problem = nil
        saveList()
        // Last: until here the old settings still needed it.
        if old.secretsInKeychain == true, new.secretsInKeychain != true {
            do { try secrets.delete(old.id) } catch {
                problem = String(localized: "The password of \(new.name) is still in the Keychain. \(String(describing: error))")
            }
        }
        return true
    }

    func setConnectsAtLogin(_ connects: Bool?, for target: ISCSITarget) {
        guard let index = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[index].connectsAtLogin = connects
        save()
    }

    /// The list, the passwords and what the daemon remembers of each disk. Returns
    /// what could not be deleted. An entry whose password stays is kept.
    func deleteEverything() -> String? {
        for target in targets where target.secretsInKeychain == true {
            do { try secrets.delete(target.id) } catch {
                return String(localized: "The password of \(target.name) is still in the Keychain. \(String(describing: error))")
            }
        }
        let folder = path.deletingLastPathComponent()
        for name in [path.lastPathComponent, "disks.json", "connections.json"] {
            let file = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do { try FileManager.default.removeItem(at: file) } catch { return error.localizedDescription }
        }
        targets = []
        knownDisks = KnownDisks()
        defaults.removeObject(forKey: "targets")
        return nil
    }

    // MARK: - Writing

    func allowsWrites(_ target: ISCSITarget) -> Bool {
        target.allowWrites ?? (readConfig()?["allowWrites"] as? Bool ?? false)
    }

    func setInterface(_ interface: String?, for target: ISCSITarget) {
        guard let index = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[index].interface = interface
        save()
    }

    func setPaths(_ paths: [NetworkPath], for target: ISCSITarget) {
        guard let index = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[index].paths = paths.isEmpty ? nil : paths
        save()
    }

    func setAllowsWrites(_ allowed: Bool, for target: ISCSITarget) {
        guard let index = targets.firstIndex(where: { $0.id == target.id }) else { return }
        targets[index].allowWrites = allowed
        save()
    }

    // MARK: - Known disks

    func reloadKnownDisks() {
        do { knownDisks = try KnownDisks.load(from: KnownDisks.path(besides: path)) } catch {
            problem = String(localized: "The record of known disks cannot be read. \(error.localizedDescription)")
        }
    }

    func isReplaced(_ target: ISCSITarget) -> Bool {
        KnownDisks.key(url: target.url).flatMap { knownDisks.disks[$0]?.replacement } != nil
    }

    /// The size before and now of a disk that waits for confirmation, in words.
    func sizes(of target: ISCSITarget) -> String? {
        guard let disk = KnownDisks.key(url: target.url).flatMap({ knownDisks.disks[$0] }),
              disk.replacement != nil, let now = disk.replacementSize else { return nil }
        guard let before = disk.size else {
            return String(localized: "Now: \(Self.size(now)). The previous size was not saved.")
        }
        if before == now {
            return String(localized: "It has the same size as before, \(Self.size(now)), but it does not identify itself as the same disk.")
        }
        // Too close to look different when rounded.
        let exact = Self.size(before) == Self.size(now)
        return String(localized: "Before: \(Self.size(before, exact: exact)). Now: \(Self.size(now, exact: exact)).")
    }

    private static func size(_ bytes: UInt64, exact: Bool = false) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .decimal, allowedUnits: exact ? .bytes : .all))
    }

    func confirmReplacement(_ target: ISCSITarget) {
        reloadKnownDisks()
        guard let key = KnownDisks.key(url: target.url) else { return }
        var changed = knownDisks
        changed.confirmReplacement(at: key)
        do {
            try changed.save(to: KnownDisks.path(besides: path))
            knownDisks = changed
        } catch {
            problem = String(localized: "The disk could not be confirmed. \(error.localizedDescription)")
        }
    }

    // MARK: - Files

    /// The file may hold CHAP passwords written by hand or by an older
    /// version: only its owner may read it.
    static func restrictAccess(to path: URL) {
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch {
            NSLog("iSCSIKit: could not restrict access to the daemon config: \(error)")
        }
    }

    /// Versions before 0.3.0 kept them in both files. Each one is removed only
    /// after reading it back from the Keychain.
    private func moveSecretsToKeychain() {
        var moved = false
        for index in targets.indices {
            let old = targets[index]
            var new = old
            guard let found = new.extractSecrets() else { continue }
            do {
                try secrets.save(found, new.id)
                guard try secrets.load(new.id) == found else { throw CocoaError(.fileReadCorruptFile) }
            } catch {
                problem = String(localized: "The password of \(old.name) is still stored unencrypted. \(String(describing: error))")
                continue
            }
            new.secretsInKeychain = true
            // The file goes first: if it fails, the next launch tries again.
            guard replaceInConfig(old, with: new) else { continue }
            targets[index] = new
            moved = true
        }
        if moved { saveList() }
    }

    /// Replaces one entry and leaves the rest of the file as it is.
    private func replaceInConfig(_ old: ISCSITarget, with new: ISCSITarget) -> Bool {
        guard FileManager.default.fileExists(atPath: path.path) else { return true }
        guard var root = readConfig(), var entries = root["targets"] as? [[String: Any]] else {
            problem = String(localized: "The password of \(old.name) is still stored unencrypted: the daemon config cannot be read.")
            return false
        }
        do {
            for index in entries.indices where entries[index]["url"] as? String == old.url
                && entries[index]["mutualPassword"] as? String == old.mutualPassword {
                let written = entries[index]["allowWrites"]
                entries[index] = try Self.entry(new)
                entries[index]["allowWrites"] = written
            }
            root["targets"] = entries
            try writeConfig(root)
            return true
        } catch {
            problem = String(localized: "The password of \(old.name) is still stored unencrypted. \(error.localizedDescription)")
            return false
        }
    }

    private func save() {
        saveList()
        do { try writeTargets() } catch {
            problem = String(localized: "The target list could not be saved. \(error.localizedDescription)")
        }
    }

    private func writeTargets() throws {
        // Preserve keys the UI does not manage (allowWrites, traceTasks…).
        var root = readConfig() ?? [:]
        root["targets"] = try targets.map(Self.entry)
        try writeConfig(root)
    }

    private func saveList() {
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: "targets") }
    }

    private static func entry(_ target: ISCSITarget) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(target)) as? [String: Any] ?? [:]
    }

    private func readConfig() -> [String: Any]? {
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func writeConfig(_ root: [String: Any]) throws {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: path, options: .atomic)
        Self.restrictAccess(to: path)
    }
}
