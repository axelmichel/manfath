import Foundation

/// A running container as reported by `docker ps`.
public struct DockerContainer: Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let composeProject: String?
    public let composeService: String?
    /// Host-side TCP ports this container publishes.
    public let hostPorts: [UInt16]

    public init(
        id: String,
        name: String,
        image: String,
        composeProject: String? = nil,
        composeService: String? = nil,
        hostPorts: [UInt16]
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.composeProject = composeProject
        self.composeService = composeService
        self.hostPorts = hostPorts
    }
}

public enum DockerAction: String, Sendable {
    case stop
    case start
    case restart
}

public enum DockerActionResult: Equatable, Sendable {
    case ok
    case cliMissing
    case failed(String)
}

/// Talks to the local Docker daemon (Docker Desktop, OrbStack, Colima,
/// Rancher Desktop, Podman with the docker shim) through the `docker`
/// CLI.
///
/// Snapshots are cached for a short TTL and concurrent callers share
/// one in-flight request, so the per-port enrichment fan-out costs one
/// `docker ps` per scan instead of one per port.
public actor DockerService {

    /// Well-known install locations. GUI apps don't inherit the shell
    /// PATH, so we probe absolute paths (ARCHITECTURE §1).
    public static let candidatePaths: [String] = [
        "/usr/local/bin/docker",
        "/opt/homebrew/bin/docker",
        NSHomeDirectory() + "/.orbstack/bin/docker",
        NSHomeDirectory() + "/.docker/bin/docker",
        NSHomeDirectory() + "/.rd/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
        "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
    ]

    /// Process names (lowercased prefixes, as lsof reports them) of the
    /// helpers that publish container ports on the host. Only ports
    /// owned by one of these are looked up — a plain `node` on 3000 is
    /// never mistaken for a container.
    static let backendNamePrefixes: [String] = [
        "com.docke",   // com.docker.backend (lsof may truncate)
        "docker",
        "vpnkit",
        "orbstack",
        "limactl",     // Colima / Lima
        "colima",
        "gvproxy",     // Podman machine
        "rancher",
    ]

    public static func isDockerBackend(processName: String) -> Bool {
        let lower = processName.lowercased()
        return backendNamePrefixes.contains { lower.hasPrefix($0) }
    }

    typealias Runner = @Sendable (_ path: String, _ args: [String], _ timeout: TimeInterval) async throws -> Subprocess.Output

    private let cliPath: String?
    private let cacheTTL: TimeInterval
    private let run: Runner
    private var cached: (at: Date, containers: [DockerContainer])?
    private var inFlight: Task<[DockerContainer], Never>?

    public init(cacheTTL: TimeInterval = 2) {
        self.cliPath = Self.candidatePaths.first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        self.cacheTTL = cacheTTL
        self.run = { try await Subprocess.run(path: $0, arguments: $1, timeout: $2) }
    }

    init(cliPath: String?, cacheTTL: TimeInterval = 2, run: @escaping Runner) {
        self.cliPath = cliPath
        self.cacheTTL = cacheTTL
        self.run = run
    }

    public var isAvailable: Bool { cliPath != nil }

    // MARK: - Listing

    /// Running containers. Empty when the CLI is missing or the daemon
    /// isn't running — both are normal states, not errors.
    public func containers() async -> [DockerContainer] {
        if let cached, Date().timeIntervalSince(cached.at) < cacheTTL {
            return cached.containers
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

    public func container(publishing hostPort: UInt16) async -> DockerContainer? {
        await containers().first { $0.hostPorts.contains(hostPort) }
    }

    private func fetch() async -> [DockerContainer] {
        guard let cliPath else { return [] }
        guard
            let out = try? await run(cliPath, ["ps", "--no-trunc", "--format", "{{json .}}"], 4),
            out.exitCode == 0
        else { return [] }
        return Self.parsePsOutput(out.stdout)
    }

    // MARK: - Actions

    /// `docker stop|start|restart <name>`. `stop` waits for the
    /// container's grace period (10 s by default), hence the timeout.
    public func perform(_ action: DockerAction, container: String) async -> DockerActionResult {
        guard let cliPath else { return .cliMissing }
        defer { cached = nil }
        do {
            let out = try await run(cliPath, [action.rawValue, container], 30)
            if out.exitCode == 0 { return .ok }
            let msg = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(msg.isEmpty ? "exit \(out.exitCode)" : msg)
        } catch {
            return .failed(String(describing: error))
        }
    }

    // MARK: - Parsing (pure, testable)

    /// One JSON object per line, as produced by `--format '{{json .}}'`.
    static func parsePsOutput(_ output: String) -> [DockerContainer] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard
                let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let id = obj["ID"] as? String,
                let names = obj["Names"] as? String
            else { return nil }
            let labels = parseLabels(obj["Labels"] as? String ?? "")
            return DockerContainer(
                id: id,
                // `Names` may hold several comma-separated aliases.
                name: names.split(separator: ",").first.map(String.init) ?? names,
                image: obj["Image"] as? String ?? "",
                composeProject: labels["com.docker.compose.project"],
                composeService: labels["com.docker.compose.service"],
                hostPorts: parsePorts(obj["Ports"] as? String ?? "")
            )
        }
    }

    /// `"0.0.0.0:5432->5432/tcp, :::5432->5432/tcp, 127.0.0.1:8080-8081->80-81/tcp, 6379/tcp"`
    /// → `[5432, 8080, 8081]`. Unpublished ports (no `->`) and UDP are skipped.
    static func parsePorts(_ raw: String) -> [UInt16] {
        var result: [UInt16] = []
        for entry in raw.split(separator: ",") {
            let item = entry.trimmingCharacters(in: .whitespaces)
            guard let arrow = item.range(of: "->") else { continue }
            let target = item[arrow.upperBound...]
            guard target.hasSuffix("/tcp") else { continue }
            let host = item[..<arrow.lowerBound]
            let portPart = host.split(separator: ":").last.map(String.init) ?? String(host)
            let bounds = portPart.split(separator: "-").compactMap { UInt16($0) }
            guard let lo = bounds.first else { continue }
            let hi = bounds.count > 1 ? bounds[1] : lo
            guard hi >= lo, hi - lo < 1000 else { continue }
            for p in lo...hi where !result.contains(p) {
                result.append(p)
            }
        }
        return result
    }

    /// `"a=1,b=2"` → `["a": "1", "b": "2"]`.
    static func parseLabels(_ raw: String) -> [String: String] {
        var labels: [String: String] = [:]
        for pair in raw.split(separator: ",") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            labels[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
        }
        return labels
    }
}
