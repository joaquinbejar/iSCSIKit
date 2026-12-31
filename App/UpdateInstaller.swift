import AppKit
import Security

/// Replaces the app with the latest release. Nothing is asked to a server of our
/// own and there is no key to keep: what is installed must be signed by this
/// team and notarized by Apple, and be the version that was offered.
@MainActor
final class UpdateInstaller: ObservableObject {
    enum Phase: Equatable { case downloading, checking, disconnecting, replacing }

    @Published private(set) var phase: Phase?
    @Published private(set) var problem: String?

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private let app: URL
    private let current: String
    private let defaults: UserDefaults

    init(app: URL = Bundle.main.bundleURL,
         current: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         defaults: UserDefaults = .standard) {
        (self.app, self.current, self.defaults) = (app, current, defaults)
    }

    /// Not from the disk image, nor where only an administrator can write.
    var canInstall: Bool {
        !app.path.contains("/AppTranslocation/") && app.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
            && FileManager.default.isWritableFile(atPath: app.path)
    }

    func install(_ version: String, daemon: DaemonController) async {
        guard phase == nil else { return }
        problem = nil
        phase = .downloading
        defer { phase = nil }
        do {
            // On the volume of the app, so that they can change places at once.
            let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: app, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = try await Self.download(version, to: folder)
            phase = .checking
            let current = current
            let new = try await Task.detached { try Self.unpack(image, version: version, over: current, in: folder) }.value
            phase = .disconnecting
            guard let paused = await daemon.pause() else {
                problem = daemon.problem?.text
                return
            }
            phase = .replacing
            do {
                defaults.set(try JSONEncoder().encode(paused), forKey: Self.pausedKey)
                try Self.exchange(new, app)
            } catch {
                defaults.removeObject(forKey: Self.pausedKey)
                await daemon.resume(paused)
                throw error
            }
            try? FileManager.default.removeItem(at: folder)  // the old one; nothing after this returns
            relaunch()
        } catch {
            problem = error.localizedDescription
        }
    }

    // MARK: - The new app

    nonisolated static func address(_ version: String) -> URL {
        URL(string: "https://github.com/joaquinbejar/iSCSIKit/releases/download/v\(version)/iSCSIKit-\(version).dmg")!
    }

    nonisolated static func download(_ version: String, to folder: URL) async throws -> URL {
        let request = URLRequest(url: address(version), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        guard let (file, response) = try? await URLSession(configuration: .ephemeral).download(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(String(localized: "The new version could not be downloaded. Check your Internet connection."))
        }
        let image = folder.appendingPathComponent("update.dmg")
        try FileManager.default.moveItem(at: file, to: image)
        return image
    }

    /// The signature is checked before the image is opened, and again on the
    /// copy that is going to be installed.
    nonisolated static func unpack(_ image: URL, version: String, over current: String, in folder: URL) throws -> URL {
        try check(image)
        let mount = folder.appendingPathComponent("image"), copy = folder.appendingPathComponent("iSCSIKit.app")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-noautoopen",
                "-mountpoint", mount.path, image.path)
        defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount.path) }
        try run("/usr/bin/ditto", mount.appendingPathComponent("iSCSIKit.app").path, copy.path)
        try check(copy, identifier: "com.taunais.iscsi-initiator")
        let info = NSDictionary(contentsOf: copy.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleShortVersionString"] as? String == version, Updates.isNewer(version, than: current) else {
            throw Failure(String(localized: "What was downloaded is not version \(version)."))
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let needed = info?["LSMinimumSystemVersion"] as? String,
           Updates.isNewer(needed, than: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)") {
            throw Failure(String(localized: "Version \(version) needs macOS \(needed) or later."))
        }
        return copy
    }

    /// Signed by this team with its Developer ID, whole, and notarized.
    nonisolated static func check(_ file: URL, identifier: String? = nil) throws {
        var text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists "
            + "and certificate leaf[subject.OU] = \"5NP3LPSUMR\" and notarized"
        if let identifier { text += " and identifier \"\(identifier)\"" }
        var code: SecStaticCode?, requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
                               | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw Failure(String(localized: "What was downloaded does not have the signature of iSCSIKit. It was not installed."))
        }
    }

    /// Both change places in one step: there is always an app there.
    nonisolated static func exchange(_ new: URL, _ old: URL) throws {
        guard renamex_np(new.path, old.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure(String(localized: "The app could not be replaced: \(String(cString: strerror(errno)))"))
        }
    }

    private nonisolated static func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(String(localized: "The new version could not be opened."))
        }
    }

    // MARK: - Afterwards

    private static let pausedKey = "pausedForUpdate"

    private func relaunch() {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "while /bin/kill -0 $0 2>/dev/null; do /bin/sleep 0.2; done; "
                           + "for n in 1 2 3 4 5 6 7 8 9 10; do /usr/bin/open \"$1\" && exit; /bin/sleep 1; done",
                           "\(getpid())", app.path]
        try? shell.run()
        // An open sheet would refuse to end, and nothing here is left to save.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
        for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
        NSApp.terminate(nil)
    }

    /// In the new app: its driver, and then the disks that were connected. Kept
    /// until it is done, also if the user has to approve something first.
    func finish(daemon: DaemonController, driver: ExtensionManager) async {
        guard let data = defaults.data(forKey: Self.pausedKey) else { return }
        guard let paused = try? JSONDecoder().decode(DaemonController.Paused.self, from: data) else {
            return defaults.removeObject(forKey: Self.pausedKey)
        }
        while !driver.hasAnswered {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
        // The old driver works too: if macOS does not replace it, or does it at the
        // next restart, the disks are not left waiting for it. But never while it
        // is being replaced.
        if let own = ExtensionManager.includedBuild, let installed = driver.installedBuild, installed != own {
            for _ in 0..<15 {
                if daemon.changeDriver({ driver.activate() }) { break }
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
            }
            while driver.isActivating {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            }
        } else {
            while driver.status != .activated {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
        }
        if await daemon.resume(paused) { defaults.removeObject(forKey: Self.pausedKey) }
    }
}
