import Foundation

/// Read access to running processes, abstracted so capture logic can be
/// tested with synthetic process trees.
public protocol ProcessInspecting: Sendable {
    func arguments(of pid: Int32) -> ProcessArgsService.Result?
    func environment(of pid: Int32) -> [String]
    func parent(of pid: Int32) -> Int32?
}

public struct LiveProcessInspector: ProcessInspecting {
    public init() {}
    public func arguments(of pid: Int32) -> ProcessArgsService.Result? { ProcessArgsService.read(pid: pid) }
    public func environment(of pid: Int32) -> [String] { ProcessArgsService.readEnvironment(pid: pid) }
    public func parent(of pid: Int32) -> Int32? { ProcessTree.parentPID(of: pid) }
}

/// Turns a live port into a `ServiceRecipe` *before* it is stopped.
///
/// For plain processes it walks up the process tree to find the command
/// the user actually typed: `npm run dev` → `sh -c vite` → `node vite.js`
/// listens on 5173, but restarting `npm run dev` is what keeps scripts,
/// env files and watchers intact. The walk stops at the user's shell,
/// a terminal, tmux or launchd.
public enum RecipeCapture {

    public struct Result: Equatable, Sendable {
        public let recipe: ServiceRecipe
        /// Ancestors to signal together with the listener (the runner
        /// found by the tree walk), so `npm run dev` doesn't linger.
        public let extraPIDs: [Int32]
    }

    public static func capture(
        port: PortInfo,
        inspector: ProcessInspecting = LiveProcessInspector(),
        now: Date = Date()
    ) -> Result {
        let name = port.enrichment?.managedServiceName
            ?? port.enrichment?.projectName
            ?? port.processName

        if let container = port.enrichment?.dockerContainer {
            return Result(
                recipe: ServiceRecipe(name: name, port: port.port, kind: .docker(container: container), stoppedAt: now),
                extraPIDs: []
            )
        }
        if let service = port.enrichment?.brewService {
            return Result(
                recipe: ServiceRecipe(name: name, port: port.port, kind: .brew(service: service), stoppedAt: now),
                extraPIDs: []
            )
        }

        let root = runnerAncestor(of: port.pid, inspector: inspector)
        let chosen = root ?? port.pid
        let args = inspector.arguments(of: chosen)
        let (command, complete) = commandLine(from: args)
        let environment = filterEnvironment(inspector.environment(of: chosen))

        let recipe = ServiceRecipe(
            name: name,
            port: port.port,
            kind: .process(
                command: command,
                workingDirectory: port.enrichment?.workingDirectory,
                environment: environment
            ),
            isComplete: complete,
            stoppedAt: now
        )
        return Result(recipe: recipe, extraPIDs: root.map { [$0] } ?? [])
    }

    // MARK: - Tree walk

    /// Executables where the walk stops: the user's interactive shell
    /// and everything above it.
    static let boundaryNames: Set<String> = [
        "zsh", "bash", "fish", "nu", "login", "launchd", "tmux", "screen",
        "terminal", "iterm2", "ghostty", "kitty", "alacritty", "wezterm-gui", "warp",
        "code helper", "code helper (plugin)", "cursor helper", "cursor helper (plugin)",
    ]

    static func runnerAncestor(of pid: Int32, inspector: ProcessInspecting, maxDepth: Int = 6) -> Int32? {
        var found: Int32?
        var current = inspector.parent(of: pid)
        var depth = 0
        while let p = current, depth < maxDepth {
            depth += 1
            guard let args = inspector.arguments(of: p) else { break }
            let exe = (args.executablePath as NSString).lastPathComponent.lowercased()
            if exe == "sh" || exe == "dash" {
                // `sh -c <script>` is how npm/yarn run package scripts;
                // a bare `sh` is someone's shell.
                if args.arguments.contains("-c") {
                    current = inspector.parent(of: p)
                    continue
                }
                break
            }
            if boundaryNames.contains(exe) { break }
            if isRunner(args) { found = p }
            current = inspector.parent(of: p)
        }
        return found
    }

    /// Package-script runners and task runners worth restarting as a whole.
    static func isRunner(_ args: ProcessArgsService.Result) -> Bool {
        let exe = (args.executablePath as NSString).lastPathComponent.lowercased()
        let scripts = args.arguments.dropFirst().prefix(2).map { ($0 as NSString).lastPathComponent.lowercased() }
        let runnerScripts: Set<String> = ["npm-cli.js", "npx-cli.js", "pnpm.cjs", "pnpm.js", "yarn.js", "yarn.cjs", "turbo"]
        if ["npm", "npx", "pnpm", "yarn", "bun", "deno", "make", "just", "turbo", "foreman", "overmind", "honcho"].contains(exe) {
            return true
        }
        if exe.hasPrefix("node") || exe == "corepack" {
            return scripts.contains(where: { runnerScripts.contains($0) })
        }
        return false
    }

    // MARK: - Command line

    /// Builds a shell command from argv. Known runner scripts are
    /// shortened (`node …/npm-cli.js run dev` → `npm run dev`); the
    /// captured PATH makes the short form resolve to the same binary.
    static func commandLine(from args: ProcessArgsService.Result?) -> (String, Bool) {
        guard let args else { return ("", false) }
        let argv = args.arguments
        let exe = args.executablePath
        let exeName = (exe as NSString).lastPathComponent

        // argv rewritten at runtime: a single "word" that isn't the
        // executable, often with spaces ("next-server (v15.1.0)").
        if argv.count <= 1 {
            let first = argv.first ?? ""
            let firstName = (first as NSString).lastPathComponent
            let looksOriginal = first.isEmpty || first == exe || firstName == exeName
            return (shellQuote([exe]), looksOriginal)
        }

        let rest = Array(argv.dropFirst())
        let scriptName = (rest[0] as NSString).lastPathComponent.lowercased()
        let shortNames: [String: String] = [
            "npm-cli.js": "npm", "npx-cli.js": "npx",
            "pnpm.cjs": "pnpm", "pnpm.js": "pnpm",
            "yarn.js": "yarn", "yarn.cjs": "yarn",
        ]
        if exeName.lowercased().hasPrefix("node"), let short = shortNames[scriptName] {
            return (([short] + rest.dropFirst().map(shellQuoteOne)).joined(separator: " "), true)
        }
        return (shellQuote([exe] + rest), true)
    }

    static func shellQuote(_ args: [String]) -> String {
        args.map(shellQuoteOne).joined(separator: " ")
    }

    static func shellQuoteOne(_ arg: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@%+=:,./-_"))
        if !arg.isEmpty, arg.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return arg
        }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Environment

    /// Session- and terminal-specific variables that must not leak into
    /// a relaunch, plus the kernel's `apple[]` keys.
    static let droppedKeys: Set<String> = [
        "_", "PWD", "OLDPWD", "SHLVL", "TERM", "COLORTERM", "SSH_AUTH_SOCK",
        "SECURITYSESSIONID", "LaunchInstanceID", "TMUX", "TMUX_PANE", "STY", "WINDOWID",
        "LC_TERMINAL", "LC_TERMINAL_VERSION",
        "executable_path", "ptr_munge", "main_stack", "stack_guard", "malloc_entropy",
        "arm64e_abi", "th_port", "dyld_file", "executable_cdhash", "executable_boothash",
    ]
    static let droppedPrefixes: [String] = [
        "TERM_", "ITERM_", "__CF", "XPC_", "VSCODE_", "GHOSTTY_", "KITTY_", "WARP_", "WEZTERM_",
    ]

    static func filterEnvironment(_ pairs: [String]) -> [String: String] {
        var env: [String: String] = [:]
        for pair in pairs {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[..<eq])
            guard !key.isEmpty,
                  !droppedKeys.contains(key),
                  !droppedPrefixes.contains(where: { key.hasPrefix($0) })
            else { continue }
            env[key] = String(pair[pair.index(after: eq)...])
        }
        return env
    }
}
