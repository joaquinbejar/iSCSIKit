import Foundation

/// What somebody needs to look into a problem, as one text file.
enum Diagnostics {
    static let agentLog = URL(fileURLWithPath: "/tmp/iscsikitd.log")
    private static let logLimit = 512 * 1024

    static func collect(reply: Control.Reply?, logs: [URL] = [DaemonController.logURL, agentLog]) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var parts = [("iSCSIKit", """
            app \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))
            macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
            saved \(Date().ISO8601Format())
            """)]
        parts.append(("driver", output("/usr/bin/systemextensionsctl", ["list"])
            .split(separator: "\n").filter { $0.contains("com.taunais.") }.joined(separator: "\n")))
        parts.append(("targets", reply.flatMap { try? encoder.encode($0) }
            .map { String(decoding: $0, as: UTF8.self) } ?? "the background process is not running"))
        for log in logs { parts.append((log.lastPathComponent, tail(of: log) ?? "none")) }
        return clean(parts.map { "== \($0)\n\($1)\n" }.joined(separator: "\n"))
    }

    /// No password should be in a log. In case one is, inside an address, it
    /// is taken out. The name of the user's folder is not needed either.
    static func clean(_ text: String, home: String = NSHomeDirectory()) -> String {
        text.replacing(/iscsi:\/\/[^\n]*@/, with: "iscsi://…@").replacingOccurrences(of: home, with: "~")
    }

    private static func tail(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file), let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > logLimit ? size - UInt64(logLimit) : 0)
        return (try? handle.readToEnd()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func output(_ tool: String, _ arguments: [String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let limit = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: limit)
        defer { limit.cancel() }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
