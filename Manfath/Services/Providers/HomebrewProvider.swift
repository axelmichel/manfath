import Foundation

/// Tags ports whose process was started by `brew services`, so the row
/// can stop/restart the service instead of killing the process (which
/// launchd may simply respawn, depending on the plist's KeepAlive).
public struct HomebrewProvider: EnrichmentProvider {
    public let id = "homebrew"

    private let homebrew: HomebrewServices
    private let executablePath: @Sendable (Int32) -> String?

    public init(homebrew: HomebrewServices) {
        self.homebrew = homebrew
        self.executablePath = { ProcessArgsService.read(pid: $0)?.executablePath }
    }

    init(homebrew: HomebrewServices, executablePath: @escaping @Sendable (Int32) -> String?) {
        self.homebrew = homebrew
        self.executablePath = executablePath
    }

    public func enrich(_ port: PortInfo) async -> Enrichment {
        // Cheap gate first: `brew` itself costs ~1 s.
        guard HomebrewServices.isHomebrewExecutable(executablePath(port.pid)) else {
            return Enrichment()
        }
        guard let service = await homebrew.service(owning: port.pid) else {
            return Enrichment()
        }
        return Enrichment(brewService: service.name)
    }
}
