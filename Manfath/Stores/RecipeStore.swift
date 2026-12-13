import Foundation
import Observation

/// Stopped services that can be started again. Persisted as JSON in
/// UserDefaults, like `SettingsStore.portGroups`.
///
/// Note: process recipes include the captured environment, so they can
/// hold whatever the original shell had (API keys in env vars, …). They
/// never leave the user's own preferences file.
@MainActor @Observable
public final class RecipeStore {

    public private(set) var stopped: [ServiceRecipe] {
        didSet { persist() }
    }

    /// Recently stopped services are kept even if a stale scan still
    /// shows their port (docker stop takes seconds; a scan that started
    /// before the stop can land after it).
    public static let pruneGracePeriod: TimeInterval = 15
    public static let maxEntries = 40

    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "stoppedServices.v1"

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults
        if let data = userDefaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([ServiceRecipe].self, from: data) {
            self.stopped = decoded
        } else {
            self.stopped = []
        }
    }

    /// In-memory store for tests and previews.
    public static func ephemeral() -> RecipeStore {
        RecipeStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    public func remember(_ recipe: ServiceRecipe) {
        var next = stopped.filter { !$0.describesSameService(as: recipe) }
        next.insert(recipe, at: 0)
        if next.count > Self.maxEntries { next.removeLast(next.count - Self.maxEntries) }
        stopped = next
    }

    public func forget(_ id: UUID) {
        stopped.removeAll { $0.id == id }
    }

    /// Replace a process recipe's command. Marks it complete — the user
    /// has looked at it.
    public func updateCommand(_ id: UUID, to command: String) {
        guard let i = stopped.firstIndex(where: { $0.id == id }),
              case .process(_, let cwd, let env) = stopped[i].kind
        else { return }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopped[i].kind = .process(command: trimmed, workingDirectory: cwd, environment: env)
        stopped[i].isComplete = true
    }

    /// Drop recipes whose service is running again (started from a
    /// terminal, by Docker Desktop, after a reboot, …).
    public func prune(
        livePorts: Set<UInt16>,
        liveContainers: Set<String>,
        liveBrewServices: Set<String>,
        now: Date = Date()
    ) {
        let next = stopped.filter { recipe in
            if now.timeIntervalSince(recipe.stoppedAt) < Self.pruneGracePeriod { return true }
            switch recipe.kind {
            case .docker(let c): return !liveContainers.contains(c)
            case .brew(let s):   return !liveBrewServices.contains(s)
            case .process:
                guard let port = recipe.port else { return true }
                return !livePorts.contains(port)
            }
        }
        if next.count != stopped.count { stopped = next }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(stopped) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
