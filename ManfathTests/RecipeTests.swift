import XCTest
@testable import ManfathCore

private struct FakeInspector: ProcessInspecting {
    var args: [Int32: ProcessArgsService.Result] = [:]
    var env: [Int32: [String]] = [:]
    var parents: [Int32: Int32] = [:]
    func arguments(of pid: Int32) -> ProcessArgsService.Result? { args[pid] }
    func environment(of pid: Int32) -> [String] { env[pid] ?? [] }
    func parent(of pid: Int32) -> Int32? { parents[pid] }
}

private func result(_ exe: String, _ argv: [String]) -> ProcessArgsService.Result {
    ProcessArgsService.Result(executablePath: exe, arguments: argv)
}

private func port(_ number: UInt16, pid: Int32, name: String = "node", enrichment: Enrichment? = nil) -> PortInfo {
    PortInfo(port: number, pid: pid, processName: name, user: "axel",
             protocolKind: .ipv4, firstSeenAt: Date(), enrichment: enrichment)
}

final class RecipeCaptureTests: XCTestCase {

    /// zsh(10) → node npm-cli.js run dev(20) → sh -c vite(30) → node vite.js(40, listens)
    private var npmTree: FakeInspector {
        FakeInspector(
            args: [
                10: result("/bin/zsh", ["-zsh"]),
                20: result("/Users/axel/.nvm/versions/node/v22/bin/node",
                           ["node", "/Users/axel/.nvm/versions/node/v22/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]),
                30: result("/bin/sh", ["sh", "-c", "vite"]),
                40: result("/Users/axel/.nvm/versions/node/v22/bin/node",
                           ["node", "/Users/axel/dev/app/node_modules/.bin/vite"]),
            ],
            env: [20: ["PATH=/Users/axel/.nvm/versions/node/v22/bin:/usr/bin", "TERM=xterm", "PORT=5173", "TERM_SESSION_ID=x"]],
            parents: [40: 30, 30: 20, 20: 10, 10: 1]
        )
    }

    func testNpmRunDevIsCapturedAsRunner() {
        let capture = RecipeCapture.capture(
            port: port(5173, pid: 40, enrichment: Enrichment(projectName: "app", workingDirectory: "/Users/axel/dev/app")),
            inspector: npmTree
        )
        XCTAssertEqual(capture.extraPIDs, [20])
        XCTAssertEqual(capture.recipe.name, "app")
        XCTAssertTrue(capture.recipe.isComplete)
        guard case .process(let command, let cwd, let env) = capture.recipe.kind else {
            return XCTFail("expected process recipe")
        }
        XCTAssertEqual(command, "npm run dev")
        XCTAssertEqual(cwd, "/Users/axel/dev/app")
        XCTAssertEqual(env["PORT"], "5173")
        XCTAssertNotNil(env["PATH"])
        XCTAssertNil(env["TERM"])
        XCTAssertNil(env["TERM_SESSION_ID"])
    }

    func testDirectlyStartedProcessUsesItsOwnArgv() {
        let inspector = FakeInspector(
            args: [
                10: result("/bin/zsh", ["-zsh"]),
                50: result("/usr/bin/python3", ["python3", "-m", "http.server", "8000"]),
            ],
            parents: [50: 10]
        )
        let capture = RecipeCapture.capture(port: port(8000, pid: 50, name: "python3"), inspector: inspector)
        XCTAssertEqual(capture.extraPIDs, [])
        XCTAssertEqual(capture.recipe.commandDescription, "/usr/bin/python3 -m http.server 8000")
    }

    func testRewrittenArgvIsMarkedIncomplete() {
        let inspector = FakeInspector(
            args: [60: result("/opt/homebrew/bin/node", ["next-server (v15.1.0)"])],
            parents: [:]
        )
        let capture = RecipeCapture.capture(port: port(3000, pid: 60), inspector: inspector)
        XCTAssertFalse(capture.recipe.isComplete)
    }

    func testDockerAndBrewRecipes() {
        let docker = RecipeCapture.capture(
            port: port(5432, pid: 1, name: "com.docker.backend",
                       enrichment: Enrichment(dockerContainer: "lightbox-db-1")),
            inspector: FakeInspector()
        )
        XCTAssertEqual(docker.recipe.kind, .docker(container: "lightbox-db-1"))
        XCTAssertEqual(docker.recipe.commandDescription, "docker start lightbox-db-1")

        let brew = RecipeCapture.capture(
            port: port(6379, pid: 2, name: "redis-server", enrichment: Enrichment(brewService: "redis")),
            inspector: FakeInspector()
        )
        XCTAssertEqual(brew.recipe.kind, .brew(service: "redis"))
    }

    func testShellQuoting() {
        XCTAssertEqual(RecipeCapture.shellQuote(["echo", "hello world", "it's"]),
                       "echo 'hello world' 'it'\\''s'")
        XCTAssertEqual(RecipeCapture.shellQuoteOne("--port=3000"), "--port=3000")
        XCTAssertEqual(RecipeCapture.shellQuoteOne(""), "''")
    }

    func testInteractiveShellStopsTheWalk() {
        // A runner *above* the user's shell (e.g. a shell spawned from a
        // make target) must not be picked up.
        let inspector = FakeInspector(
            args: [
                1: result("/usr/bin/make", ["make", "shell"]),
                2: result("/bin/zsh", ["zsh"]),
                3: result("/opt/homebrew/bin/node", ["node", "server.js"]),
            ],
            parents: [3: 2, 2: 1]
        )
        XCTAssertNil(RecipeCapture.runnerAncestor(of: 3, inspector: inspector))
    }
}

@MainActor
final class RecipeStoreTests: XCTestCase {

    private func processRecipe(port: UInt16, command: String = "npm run dev", stoppedAt: Date = Date()) -> ServiceRecipe {
        ServiceRecipe(name: "app", port: port,
                      kind: .process(command: command, workingDirectory: "/tmp", environment: [:]),
                      stoppedAt: stoppedAt)
    }

    func testRememberReplacesSameService() {
        let store = RecipeStore.ephemeral()
        store.remember(processRecipe(port: 3000))
        store.remember(processRecipe(port: 3000, command: "pnpm dev"))
        XCTAssertEqual(store.stopped.count, 1)
        XCTAssertEqual(store.stopped.first?.commandDescription, "pnpm dev")
    }

    func testPersistsAcrossInstances() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        RecipeStore(userDefaults: defaults).remember(processRecipe(port: 4000))
        XCTAssertEqual(RecipeStore(userDefaults: defaults).stopped.first?.port, 4000)
    }

    func testPruneRespectsGracePeriod() {
        let store = RecipeStore.ephemeral()
        let now = Date()
        store.remember(processRecipe(port: 3000, stoppedAt: now))
        store.remember(processRecipe(port: 4000, stoppedAt: now.addingTimeInterval(-60)))
        store.prune(livePorts: [3000, 4000], liveContainers: [], liveBrewServices: [], now: now)
        XCTAssertEqual(store.stopped.map(\.port), [3000])
    }

    func testPruneContainersAndBrew() {
        let store = RecipeStore.ephemeral()
        let old = Date().addingTimeInterval(-60)
        store.remember(ServiceRecipe(name: "db", port: 5432, kind: .docker(container: "db"), stoppedAt: old))
        store.remember(ServiceRecipe(name: "redis", port: 6379, kind: .brew(service: "redis"), stoppedAt: old))
        store.prune(livePorts: [], liveContainers: ["db"], liveBrewServices: [])
        XCTAssertEqual(store.stopped.map(\.name), ["redis"])
    }

    func testUpdateCommandMarksComplete() {
        let store = RecipeStore.ephemeral()
        var recipe = processRecipe(port: 3000)
        recipe.isComplete = false
        store.remember(recipe)
        store.updateCommand(recipe.id, to: "  npm run dev  ")
        XCTAssertEqual(store.stopped.first?.commandDescription, "npm run dev")
        XCTAssertEqual(store.stopped.first?.isComplete, true)
    }

    func testCodableRoundTrip() throws {
        let recipe = ServiceRecipe(name: "x", port: 1, kind: .process(command: "a", workingDirectory: nil, environment: ["K": "V"]))
        let decoded = try JSONDecoder().decode(ServiceRecipe.self, from: JSONEncoder().encode(recipe))
        XCTAssertEqual(decoded, recipe)
    }
}

final class ProcessEnvironmentParseTests: XCTestCase {

    func testParsesEnvAfterArgvAndStopsAtTerminator() {
        var bytes = [UInt8]()
        withUnsafeBytes(of: Int32(2).littleEndian) { bytes.append(contentsOf: $0) }
        bytes += Array("/usr/bin/node".utf8) + [0]
        while bytes.count % 8 != 0 { bytes.append(0) }
        for s in ["node", "server.js", "PATH=/usr/bin", "PORT=3000"] {
            bytes += Array(s.utf8) + [0]
        }
        bytes += [0, 0]
        bytes += Array("executable_path=/usr/bin/node".utf8) + [0]

        XCTAssertEqual(
            ProcessArgsService.parseEnvironment(buffer: bytes, length: bytes.count),
            ["PATH=/usr/bin", "PORT=3000"]
        )
    }
}
