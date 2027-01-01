import Foundation
import SystemExtensions
import os

/// Drives activation/deactivation of the iSCSIKit driver extension.
final class ExtensionManager: NSObject, ObservableObject {
    static let dextIdentifier = "com.taunais.iscsi-initiator.dext"

    enum Status: Equatable {
        case unknown
        case activating
        case needsApproval
        case activated
        /// Deactivation accepted; macOS unloads a dext only at the next
        /// reboot, and System Settings keeps listing it until then.
        case removalPendingReboot
        case removed
        case failed(String)
    }

    @Published var status: Status = .unknown
    /// CFBundleVersion of the driver that macOS uses.
    @Published private(set) var installedBuild: String?
    /// Whether macOS has said if there is one.
    private(set) var hasAnswered = false

    static var includedBuild: String? {
        let driver = Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Library/SystemExtensions/\(dextIdentifier).dext")
        return Bundle(url: driver)?.infoDictionary?["CFBundleVersion"] as? String
    }

    private let log = Logger(subsystem: "com.taunais.iscsikit", category: "ExtensionManager")
    private var propertiesProbe: OSSystemExtensionRequest?
    private var deactivation: OSSystemExtensionRequest?
    /// Until it ends, the driver that macOS reports is still the old one.
    private var activation: OSSystemExtensionRequest?
    var isActivating: Bool { activation != nil }
    var isDeactivating: Bool { deactivation != nil }

    override init() {
        super.init()
        refreshStatus()
    }

    /// Queries the real state of the installed extension so the UI never
    /// lies at launch.
    func refreshStatus() {
        let request = OSSystemExtensionRequest.propertiesRequest(
            forExtensionWithIdentifier: Self.dextIdentifier,
            queue: .main
        )
        request.delegate = self
        propertiesProbe = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func activate() {
        status = .activating
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.dextIdentifier,
            queue: .main
        )
        request.delegate = self
        activation = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: Self.dextIdentifier,
            queue: .main
        )
        request.delegate = self
        deactivation = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }
}

extension ExtensionManager: OSSystemExtensionRequestDelegate {
    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        log.info("replacing \(existing.bundleShortVersion) with \(ext.bundleShortVersion)")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        log.info("needs user approval (System Settings > Login Items & Extensions)")
        status = .needsApproval
    }

    func request(_ request: OSSystemExtensionRequest,
                 foundProperties properties: [OSSystemExtensionProperties]) {
        propertiesProbe = nil
        installedBuild = properties.first { $0.isEnabled }?.bundleVersion
        hasAnswered = true
        guard activation == nil else { return }
        if properties.contains(where: { $0.isEnabled }) {
            status = .activated
        } else if properties.contains(where: { $0.isAwaitingUserApproval }) {
            status = .needsApproval
        } else {
            status = .unknown
        }
        log.info("status probe: \(properties.count) installed version(s)")
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard request !== propertiesProbe else { return }
        log.info("finished: \(String(describing: result))")
        if request === deactivation {
            deactivation = nil
            // A dext is never unloaded live: the OS reports the removal as
            // completing after reboot, and the extension stays visible in
            // System Settings until then. Say so instead of "active".
            status = result == .willCompleteAfterReboot ? .removalPendingReboot : .removed
            return
        }
        activation = nil
        status = .activated
        refreshStatus()  // which one it is now
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if request === propertiesProbe {
            // No extension installed yet — probe reports an error, not a lie.
            propertiesProbe = nil
            hasAnswered = true
            if activation == nil { status = .unknown }
            return
        }
        if request === deactivation { deactivation = nil }
        if request === activation { activation = nil }
        log.error("failed: \(error.localizedDescription)")
        status = .failed(error.localizedDescription)
    }
}
