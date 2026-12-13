import Foundation

/// Metadata that enrichment providers attach to a `PortInfo` after the
/// initial scan. All fields optional — each provider fills what it can.
public struct Enrichment: Codable, Hashable, Sendable {
    public var framework: FrameworkHint?
    public var projectName: String?
    public var workingDirectory: String?
    public var commandPath: String?
    public var openFileCount: Int?
    public var dockerContainer: String?
    public var httpStatus: Int?
    public var httpLatencyMs: Int?
    public var category: ProcessCategory?
    /// Image of the container publishing this port, e.g. `postgres:16`.
    public var dockerImage: String?
    /// `com.docker.compose.project` label, when started via Compose.
    public var dockerComposeProject: String?
    /// Formula name when the process is managed by `brew services`.
    public var brewService: String?

    public init(
        framework: FrameworkHint? = nil,
        projectName: String? = nil,
        workingDirectory: String? = nil,
        commandPath: String? = nil,
        openFileCount: Int? = nil,
        dockerContainer: String? = nil,
        httpStatus: Int? = nil,
        httpLatencyMs: Int? = nil,
        category: ProcessCategory? = nil,
        dockerImage: String? = nil,
        dockerComposeProject: String? = nil,
        brewService: String? = nil
    ) {
        self.framework = framework
        self.projectName = projectName
        self.workingDirectory = workingDirectory
        self.commandPath = commandPath
        self.openFileCount = openFileCount
        self.dockerContainer = dockerContainer
        self.httpStatus = httpStatus
        self.httpLatencyMs = httpLatencyMs
        self.category = category
        self.dockerImage = dockerImage
        self.dockerComposeProject = dockerComposeProject
        self.brewService = brewService
    }

    /// Merge another enrichment into this one, preferring the other's
    /// non-nil values. Used by `EnrichmentCoordinator` to fold provider
    /// results together.
    public mutating func merge(_ other: Enrichment) {
        // Framework: prefer a specific signal over `.unknown`. Without
        // this rule the parallel providers would clobber each other
        // non-deterministically, e.g. HTTPProbe says `.nextjs` and
        // CwdProvider returns `.unknown` → final answer becomes `.unknown`.
        if let v = other.framework, v != .unknown {
            framework = v
        } else if framework == nil, other.framework != nil {
            framework = other.framework
        }
        if let v = other.projectName { projectName = v }
        if let v = other.workingDirectory { workingDirectory = v }
        if let v = other.commandPath { commandPath = v }
        if let v = other.openFileCount { openFileCount = v }
        if let v = other.dockerContainer { dockerContainer = v }
        if let v = other.httpStatus { httpStatus = v }
        if let v = other.httpLatencyMs { httpLatencyMs = v }
        if let v = other.category { category = v }
        if let v = other.dockerImage { dockerImage = v }
        if let v = other.dockerComposeProject { dockerComposeProject = v }
        if let v = other.brewService { brewService = v }
    }
}

extension Enrichment {
    /// Name of the container or brew service that owns the port, if
    /// it is managed by something better than a raw kill.
    public var managedServiceName: String? {
        dockerContainer ?? brewService
    }

    /// The command the stop action runs, shown in the row tooltip.
    public var stopCommand: String? {
        if dockerContainer != nil { return "docker stop" }
        if brewService != nil { return "brew services stop" }
        return nil
    }
}

public enum FrameworkHint: String, Codable, Hashable, Sendable {
    case nextjs
    case vite
    case cra
    case rails
    case django
    case flask
    case express
    case spring
    case rustRocket
    case rustActix
    case goStdlib
    case nuxt
    case astro
    case svelte
    case remix
    case unknown

    var rowLabel: String? {
        switch self {
        case .nextjs:     return "next.js"
        case .vite:       return "vite"
        case .cra:        return "cra"
        case .rails:      return "rails"
        case .django:     return "django"
        case .flask:      return "flask"
        case .express:    return "express"
        case .spring:     return "spring"
        case .rustRocket: return "rocket"
        case .rustActix:  return "actix"
        case .goStdlib:   return "go"
        case .nuxt:       return "nuxt"
        case .astro:      return "astro"
        case .svelte:     return "svelte"
        case .remix:      return "remix"
        case .unknown:    return nil
        }
    }
}
