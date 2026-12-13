import Foundation

/// Starts process recipes detached from any terminal. Output goes to
/// `~/Library/Logs/Manfath/<name>-<port>.log`.
public actor ProcessLauncher {

    public enum Result: Equatable, Sendable {
        case started(pid: Int32)
        case failed(String)
    }

    /// A process that exits within this window with a non-zero status
    /// is reported as a failed start.
    public static let earlyExitWindow: TimeInterval = 5

    public static var logDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Manfath", isDirectory: true)
    }

    public static func logURL(for recipe: ServiceRecipe) -> URL {
        logDirectory.appendingPathComponent(recipe.logFileName)
    }

    /// Keeps `Process` objects alive until they exit.
    private var running: [Int32: Process] = [:]

    public init() {}

    /// - Parameter onEarlyExit: called (off the main thread) with the exit
    ///   status if the process dies within `earlyExitWindow`.
    public func launch(
        command: String,
        workingDirectory: String?,
        environment: [String: String],
        logURL: URL,
        onEarlyExit: @escaping @Sendable (Int32) -> Void
    ) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // With a captured environment (PATH incl. nvm/asdf shims) a plain
        // shell is enough and avoids profile side effects; without one,
        // a login shell rebuilds PATH from the user's profile.
        process.arguments = [environment.isEmpty ? "-lc" : "-c", command]

        if let cwd = workingDirectory, FileManager.default.fileExists(atPath: cwd) {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        }
        process.environment = ProcessInfo.processInfo.environment
            .merging(environment) { _, captured in captured }

        let log: FileHandle
        do {
            log = try Self.openLog(at: logURL, command: command, workingDirectory: workingDirectory)
        } catch {
            return .failed("log: \(error.localizedDescription)")
        }
        process.standardOutput = log
        process.standardError = log
        process.standardInput = FileHandle.nullDevice

        let startedAt = Date()
        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            let pid = proc.processIdentifier
            try? log.close()
            if Date().timeIntervalSince(startedAt) < Self.earlyExitWindow, status != 0 {
                onEarlyExit(status)
            }
            Task { await self?.forget(pid: pid) }
        }

        do {
            try process.run()
        } catch {
            try? log.close()
            return .failed(error.localizedDescription)
        }
        let pid = process.processIdentifier
        running[pid] = process
        return .started(pid: pid)
    }

    private func forget(pid: Int32) {
        running[pid] = nil
    }

    private static func openLog(at url: URL, command: String, workingDirectory: String?) throws -> FileHandle {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let header = "\n=== \(ISO8601DateFormatter().string(from: Date()))  \(workingDirectory ?? "~")\n$ \(command)\n"
        try handle.write(contentsOf: Data(header.utf8))
        return handle
    }
}
