import Foundation

/// Maps ports published by a Docker backend (Docker Desktop, OrbStack,
/// Colima, …) to the container behind them. Without this the row would
/// just say "com.docker.backend" and land in the hidden app-helper bucket.
public struct DockerProvider: EnrichmentProvider {
    public let id = "docker"

    private let docker: DockerService

    public init(docker: DockerService) {
        self.docker = docker
    }

    public func enrich(_ port: PortInfo) async -> Enrichment {
        guard DockerService.isDockerBackend(processName: port.processName) else {
            return Enrichment()
        }
        guard let container = await docker.container(publishing: port.port) else {
            return Enrichment()
        }
        return Enrichment(
            dockerContainer: container.name,
            dockerImage: container.image,
            dockerComposeProject: container.composeProject
        )
    }
}
