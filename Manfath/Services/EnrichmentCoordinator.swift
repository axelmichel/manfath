import Foundation

/// Runs the independent providers in parallel for one port. PortStore
/// retains the result and owns the lifetime of the request.
public struct EnrichmentCoordinator: Sendable {

    private let providers: [any EnrichmentProvider]

    public init(providers: [any EnrichmentProvider]) {
        self.providers = providers
    }

    public func enrich(_ port: PortInfo) async -> Enrichment {
        var merged = await withTaskGroup(of: Enrichment.self) { group in
            for provider in providers {
                _ = group.addTaskUnlessCancelled { await provider.enrich(port) }
            }
            var acc = Enrichment()
            for await partial in group {
                acc.merge(partial)
            }
            return acc
        }
        // Once every provider has reported, we know enough to bucket
        // the port into a category. Doing it here (rather than in a
        // provider) keeps the decision in one place.
        if let container = merged.dockerContainer {
            // The process is only Docker's port forwarder; what the user
            // cares about is the container. Override the cwd provider's
            // guess ("Docker" from the .app bundle) deterministically
            // here rather than relying on provider completion order.
            merged.projectName = container
            merged.category = CategoryClassifier.classifyContainer(
                image: merged.dockerImage,
                framework: merged.framework
            )
        } else {
            if let service = merged.brewService {
                // `postgresql@16` says more than the data dir's name.
                merged.projectName = service
            }
            merged.category = CategoryClassifier.classify(
                processName: port.processName,
                executablePath: merged.commandPath,
                framework: merged.framework
            )
        }
        return merged
    }
}
