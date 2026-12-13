import Foundation

/// How to bring a stopped service back. Captured at stop time by
/// `RecipeCapture`, persisted by `RecipeStore`, executed by
/// `PortStore.start(_:)`.
public struct ServiceRecipe: Codable, Hashable, Identifiable, Sendable {

    public enum Kind: Codable, Hashable, Sendable {
        /// Run `command` through zsh in `workingDirectory` with the
        /// environment captured from the original process.
        case process(command: String, workingDirectory: String?, environment: [String: String])
        case docker(container: String)
        case brew(service: String)
    }

    public let id: UUID
    public var name: String
    public var port: UInt16?
    public var kind: Kind
    /// False when the command line could not be recovered reliably —
    /// some programs overwrite their argv at runtime (Node's
    /// `process.title`, e.g. `next-server (v15.1)`). The UI asks the
    /// user to edit the command before starting.
    public var isComplete: Bool
    public var stoppedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        port: UInt16?,
        kind: Kind,
        isComplete: Bool = true,
        stoppedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.port = port
        self.kind = kind
        self.isComplete = isComplete
        self.stoppedAt = stoppedAt
    }

    /// What the start button runs, for display.
    public var commandDescription: String {
        switch kind {
        case .process(let command, _, _): return command
        case .docker(let container):      return "docker start \(container)"
        case .brew(let service):          return "brew services start \(service)"
        }
    }

    public var isProcess: Bool {
        if case .process = kind { return true }
        return false
    }

    /// Two recipes describe the same service — the newer one replaces
    /// the older in `RecipeStore`.
    public func describesSameService(as other: ServiceRecipe) -> Bool {
        switch (kind, other.kind) {
        case (.docker(let a), .docker(let b)):
            return a == b
        case (.brew(let a), .brew(let b)):
            return a == b
        case (.process(let a, let wa, _), .process(let b, let wb, _)):
            if a == b && wa == wb { return true }
            return port != nil && port == other.port
        default:
            return false
        }
    }

    /// File name for this service's launch log.
    public var logFileName: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
        let cleaned = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let suffix = port.map { "-\($0)" } ?? ""
        return (cleaned.isEmpty ? "service" : cleaned) + suffix + ".log"
    }
}
