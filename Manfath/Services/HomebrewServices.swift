import Darwin
import Foundation

/// A service as reported by `brew services info --all --json`.
public struct BrewService: Equatable, Sendable {
    /// Formula name, e.g. `postgresql@16`. This is what `brew services`
    /// commands take.
    public let name: String
    public let pid: Int32?
    /// `root` for services started with `sudo brew services`.
    public let user: String?
    public let running: Bool

    public init(name: String, pid: Int32?, user: String?, running: Bool) {
        self.name = name
        self.pid = pid
        self.user = user
        self.running = running
    }
}

public enum BrewAction: String, Sendable {
    case stop
    case start
    case restart
}

public enum BrewActionResult: Equatable, Sendable {
    case ok
    case cliMissing
    /// The service belongs to root; we never prompt for sudo
    /// (ARCHITECTURE §9).
    case requiresRoot
    case failed(String)
}

/// Finds and controls processes managed by `brew services` (launchd
/// agents named `homebrew.mxcl.<formula>`).
///
/// `brew` is a Ruby program and takes about a second per call, so the
/// service list is cached for a few seconds, shared between concurrent
/// callers, and only requested for executables that live inside a
/// Homebrew prefix.
public actor HomebrewServices {

    public static let candidatePaths: [String] = [
        "/opt/homebrew/bin/brew",   // Apple Silicon
        "/usr/local/bin/brew",      // Intel
    ]

    /// Executables under these prefixes may belong to a brew service.
    static let homebrewPrefixes: [String] = [
        "/opt/homebrew/",
        "/usr/local/Cellar/",
        "/usr/local/opt/",
    ]

    public static func isHomebrewExecutable(_ path: String?) -> Bool {
        guard let path else { return false }
        return homebrewPrefixes.contains { path.hasPrefix($0) }
    }

    typealias Runner = @Sendable (_ path: String, _ args: [String], _ timeout: TimeInterval) async throws -> Subprocess.Output
    typealias ParentLookup = @Sendable (Int32) -> Int32?

    private let cliPath: String?
    private let cacheTTL: TimeInterval
    private let run: Runner
    private let parentOf: ParentLookup
    private var cached: (at: Date, services: [BrewService])?
    private var inFlight: Task<[BrewService], Never>?

    public init(cacheTTL: TimeInterval = 5) {
        self.cliPath = Self.candidatePaths.first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        self.cacheTTL = cacheTTL
        self.run = {
            try await Subprocess.run(
                path: $0, arguments: $1, timeout: $2,
                // Never let a status query turn into a 30 s auto-update.
                environment: [
                    "HOMEBREW_NO_AUTO_UPDATE": "1",
                    "HOMEBREW_NO_ENV_HINTS": "1",
                    "HOMEBREW_NO_ANALYTICS": "1",
                ]
            )
        }
        self.parentOf = ProcessTree.parentPID
    }

    init(
        cliPath: String?,
        cacheTTL: TimeInterval = 5,
        parentOf: @escaping ParentLookup = { _ in nil },
        run: @escaping Runner
    ) {
        self.cliPath = cliPath
        self.cacheTTL = cacheTTL
        self.parentOf = parentOf
        self.run = run
    }

    // MARK: - Listing

    public func services() async -> [BrewService] {
        if let cached, Date().timeIntervalSince(cached.at) < cacheTTL {
            return cached.services
        }
        if let inFlight {
            return await inFlight.value
        }
        let task = Task { await self.fetch() }
        inFlight = task
        let result = await task.value
        inFlight = nil
        cached = (Date(), result)
        return result
    }

    /// The running service whose launchd process is `pid` or one of its
    /// ancestors (up to 4 levels). The ancestor walk catches wrappers
    /// such as `mysqld_safe` → `mysqld`, where the listening process is
    /// a child of the one launchd started.
    public func service(owning pid: Int32) async -> BrewService? {
        let running = await services().filter { $0.running && $0.pid != nil }
        guard !running.isEmpty else { return nil }
        var current: Int32? = pid
        for _ in 0..<5 {
            guard let p = current else { break }
            if let hit = running.first(where: { $0.pid == p }) { return hit }
            current = parentOf(p)
        }
        return nil
    }

    private func fetch() async -> [BrewService] {
        guard let cliPath else { return [] }
        guard
            let out = try? await run(cliPath, ["services", "info", "--all", "--json"], 15),
            out.exitCode == 0
        else { return [] }
        return Self.parseInfo(out.stdout)
    }

    // MARK: - Actions

    public func perform(_ action: BrewAction, service: String) async -> BrewActionResult {
        guard let cliPath else { return .cliMissing }
        if let known = cached?.services.first(where: { $0.name == service }),
           known.user == "root", getuid() != 0 {
            return .requiresRoot
        }
        defer { cached = nil }
        do {
            let out = try await run(cliPath, ["services", action.rawValue, service], 45)
            if out.exitCode == 0 { return .ok }
            let msg = (out.stderr.isEmpty ? out.stdout : out.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(msg.isEmpty ? "exit \(out.exitCode)" : msg)
        } catch {
            return .failed(String(describing: error))
        }
    }

    // MARK: - Parsing (pure, testable)

    static func parseInfo(_ output: String) -> [BrewService] {
        guard
            let data = output.data(using: .utf8),
            let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return array.compactMap { obj in
            guard let name = obj["name"] as? String else { return nil }
            let pid = (obj["pid"] as? NSNumber).map { Int32(truncating: $0) }
            let running = (obj["running"] as? Bool) ?? ((obj["status"] as? String) == "started")
            return BrewService(
                name: name,
                pid: (pid ?? 0) > 0 ? pid : nil,
                user: obj["user"] as? String,
                running: running
            )
        }
    }
}

/// Parent-process lookup via `sysctl(KERN_PROC_PID)`.
enum ProcessTree {
    static func parentPID(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let ppid = info.kp_eproc.e_ppid
        // 1 = launchd itself; stop there.
        return ppid > 1 ? ppid : nil
    }
}
