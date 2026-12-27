import Foundation

/// The daemon's stdout and stderr. They usually end up in a file, on a disk that
/// may be waiting for us, so no queue that serves tasks writes there itself.
enum Output {
    private static let queue = DispatchQueue(label: "com.taunais.iscsikit.output")
    /// Lines past this many unwritten ones are dropped.
    private static let room = DispatchSemaphore(value: 1000)

    static func write(_ text: String, to descriptor: Int32) {
        guard room.wait(timeout: .now()) == .success else { return }
        queue.async {
            defer { room.signal() }
            let bytes = [UInt8]((text + "\n").utf8)
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    /// False when it could not be written in time.
    static func flush(seconds: Double) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + seconds) == .success
    }
}

func say(_ text: String) { Output.write(text, to: STDOUT_FILENO) }
func logError(_ text: String) { Output.write(text, to: STDERR_FILENO) }
