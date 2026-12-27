import Foundation
import IOKit

/// Unregistering a running SMAppService can kill it during a flush. Ask
/// launchd for a normal stop first. A busy daemon stays registered.
enum AgentShutdown {
    enum Activity { case idle, active, unknown }

    static func activity() -> Activity {
        var controllers: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("IOUserSCSIParallelInterfaceController"),
            &controllers) == KERN_SUCCESS else { return .unknown }
        defer { IOObjectRelease(controllers) }
        while case let controller = IOIteratorNext(controllers), controller != 0 {
            defer { IOObjectRelease(controller) }
            guard let name = IORegistryEntryCreateCFProperty(
                controller, "IOUserClass" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String else { return .unknown }
            guard name == "iSCSIKitDext" else { continue }
            // Both the daemon's user client and targets left by a dead
            // daemon are direct children. Neither may remain.
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(controller, kIOServicePlane,
                                                  &children) == KERN_SUCCESS else { return .unknown }
            defer { IOObjectRelease(children) }
            let child = IOIteratorNext(children)
            if child != 0 {
                IOObjectRelease(child)
                return .active
            }
            guard IOIteratorIsValid(children) != 0 else { return .unknown }
        }
        return IOIteratorIsValid(controllers) != 0 ? .idle : .unknown
    }

    private static func requestStop() -> Bool {
        let launchctl = Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["kill", "SIGTERM", "gui/\(getuid())/com.taunais.iscsikit.daemon"]
        launchctl.standardOutput = FileHandle.nullDevice
        launchctl.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        launchctl.terminationHandler = { _ in done.signal() }
        do { try launchctl.run() } catch { return false }
        guard done.wait(timeout: .now() + 5) == .success else {
            launchctl.terminate()
            return false
        }
        return launchctl.terminationStatus == 0
    }

    /// Run off the main thread. A successful signal only means delivery.
    static func prepare(
        read: () -> Activity = activity,
        stop: () -> Bool = requestStop,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: () -> Void = { Thread.sleep(forTimeInterval: 0.25) }
    ) -> Bool {
        let end = now() + 165
        switch read() {
        case .unknown: return false
        case .active: guard stop() else { return false }
        case .idle:
            pause()
            return read() == .idle
        }
        repeat {
            pause()
            switch read() {
            case .idle: return true
            case .unknown: return false
            case .active: continue
            }
        } while now() < end
        return false
    }
}
