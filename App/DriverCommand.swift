import Foundation
import SystemExtensions

/// Headless driver management: `iSCSIKit --driver activate|status`.
///
/// Lets a script install or replace the driver with nobody at the screen.
/// macOS asks for approval only the first time a team's extension is
/// installed; replacing it with a newer build inherits that approval.
/// Nothing here bypasses the approval: exit code 3 reports that it is needed.
final class DriverCommand: NSObject, OSSystemExtensionRequestDelegate {
    enum ExitCode: Int32 {
        case ok = 0, failed = 1, usage = 2, needsApproval = 3, needsReboot = 4, timeout = 5
    }

    /// Runs the command and exits if the arguments ask for one.
    static func runIfRequested(_ arguments: [String] = CommandLine.arguments) {
        guard let flag = arguments.firstIndex(of: "--driver") else { return }
        let command = DriverCommand()
        let id = ExtensionManager.dextIdentifier
        let request: OSSystemExtensionRequest
        switch arguments.dropFirst(flag + 1).first {
        case "activate":
            request = .activationRequest(forExtensionWithIdentifier: id, queue: .main)
        case "status":
            request = .propertiesRequest(forExtensionWithIdentifier: id, queue: .main)
        default:
            finish(.usage, "usage: iSCSIKit --driver activate|status")
        }
        request.delegate = command
        OSSystemExtensionManager.shared.submitRequest(request)
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            finish(.timeout, "no answer from macOS in 90 s")
        }
        withExtendedLifetime(command) { dispatchMain() }
    }

    private static func finish(_ code: ExitCode, _ message: String) -> Never {
        // The marker lets a caller read the result through `open`, which does
        // not propagate the app's exit status.
        print("\(message)\nDRIVER_EXIT=\(code.rawValue)")
        fflush(stdout)
        exit(code.rawValue)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties)
        -> OSSystemExtensionRequest.ReplacementAction {
        print("replacing build \(existing.bundleVersion) with \(ext.bundleVersion)")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Self.finish(.needsApproval, "first install: approve it in System Settings > "
                    + "General > Login Items & Extensions > Driver Extensions")
    }

    func request(_ request: OSSystemExtensionRequest,
                 foundProperties properties: [OSSystemExtensionProperties]) {
        for p in properties {
            print("build \(p.bundleVersion) enabled=\(p.isEnabled) "
                  + "awaitingApproval=\(p.isAwaitingUserApproval) uninstalling=\(p.isUninstalling)")
        }
        Self.finish(.ok, "\(properties.count) version(s) installed")
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        if result == .willCompleteAfterReboot {
            Self.finish(.needsReboot, "accepted; takes effect after a reboot")
        }
        Self.finish(.ok, "driver active")
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Self.finish(.failed, "failed: \(error.localizedDescription) (\((error as NSError).code))")
    }
}
