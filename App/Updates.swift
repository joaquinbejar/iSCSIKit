import Foundation

/// Asks GitHub for the latest release, once a day unless turned off. It only
/// tells: replacing the app needs every disk disconnected, so when
/// `UpdateInstaller` does it is up to the user.
@MainActor
final class Updates: ObservableObject {
    /// A version newer than this one.
    @Published private(set) var available: String?
    @Published private(set) var isChecking = false
    /// The answer to "Look Now".
    @Published private(set) var message: String?
    @Published var isAutomatic: Bool {
        didSet { defaults.set(!isAutomatic, forKey: "noUpdateChecks") }
    }

    let current: String
    private let defaults: UserDefaults
    private let fetch: @Sendable () async throws -> Data

    nonisolated static let latest = URL(string: "https://api.github.com/repos/joaquinbejar/iSCSIKit/releases/latest")!

    init(current: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         defaults: UserDefaults = .standard,
         fetch: @escaping @Sendable () async throws -> Data = Updates.download) {
        self.current = current
        self.defaults = defaults
        self.fetch = fetch
        isAutomatic = !defaults.bool(forKey: "noUpdateChecks")
        if let seen = defaults.string(forKey: "latestVersion"), Self.isNewer(seen, than: current) { available = seen }
    }

    nonisolated static func download() async throws -> Data {
        let request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// Its page, made here: nothing in the answer decides what is opened.
    var page: URL? {
        available.flatMap { URL(string: "https://github.com/joaquinbejar/iSCSIKit/releases/tag/v\($0)") }
    }

    func checkIfDue(now: Date = Date()) async {
        let last = defaults.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard isAutomatic, !isChecking, abs(now.timeIntervalSince(last)) > 86_400 else { return }
        await check(now: now)
        message = nil  // nobody asked
    }

    func check(now: Date = Date()) async {
        guard !isChecking else { return }
        isChecking = true
        message = nil
        defer { isChecking = false }
        // Also after a failure: without a network it is not tried every hour.
        defaults.set(now, forKey: "lastUpdateCheck")
        guard let data = try? await fetch(), let version = Self.version(in: data) else {
            message = String(localized: "The latest version could not be found. Check your Internet connection.")
            return
        }
        defaults.set(version, forKey: "latestVersion")
        available = Self.isNewer(version, than: current) ? version : nil
        if available == nil { message = String(localized: "You have the latest version.") }
    }

    nonisolated static func version(in answer: Data) -> String? {
        struct Release: Decodable { var tag_name: String }
        guard let tag = try? JSONDecoder().decode(Release.self, from: answer).tag_name,
              tag.wholeMatch(of: /v\d{1,4}(\.\d{1,4}){1,3}/) != nil else { return nil }
        return String(tag.dropFirst())
    }

    nonisolated static func isNewer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }
}
