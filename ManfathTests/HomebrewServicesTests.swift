import XCTest
@testable import ManfathCore

final class HomebrewServicesTests: XCTestCase {

    private let sample = """
    [
      {"name":"postgresql@16","service_name":"homebrew.mxcl.postgresql@16","running":true,"loaded":true,"schedulable":false,"pid":812,"exit_code":0,"user":"axel","status":"started"},
      {"name":"redis","service_name":"homebrew.mxcl.redis","running":false,"loaded":false,"schedulable":false,"pid":null,"exit_code":null,"user":null,"status":"none"},
      {"name":"mysql","service_name":"homebrew.mxcl.mysql","running":true,"loaded":true,"schedulable":false,"pid":900,"exit_code":0,"user":"axel","status":"started"},
      {"name":"dnsmasq","service_name":"homebrew.mxcl.dnsmasq","running":true,"loaded":true,"schedulable":false,"pid":77,"exit_code":0,"user":"root","status":"started"}
    ]
    """

    private func service(
        parents: [Int32: Int32] = [:],
        calls: ArgsLog? = nil,
        exitCode: Int32 = 0
    ) -> HomebrewServices {
        let json = sample
        return HomebrewServices(
            cliPath: "/fake/brew",
            parentOf: { parents[$0] }
        ) { _, args, _ in
            await calls?.append(args)
            if args.starts(with: ["services", "info"]) {
                return .init(exitCode: 0, stdout: json, stderr: "")
            }
            return .init(exitCode: exitCode, stdout: "", stderr: exitCode == 0 ? "" : "Error: boom\n")
        }
    }

    // MARK: - Parsing

    func testParseInfo() {
        let list = HomebrewServices.parseInfo(sample)
        XCTAssertEqual(list.count, 4)
        XCTAssertEqual(list[0], BrewService(name: "postgresql@16", pid: 812, user: "axel", running: true))
        XCTAssertEqual(list[1], BrewService(name: "redis", pid: nil, user: nil, running: false))
    }

    func testParseInfoGarbage() {
        XCTAssertTrue(HomebrewServices.parseInfo("Error: something").isEmpty)
    }

    func testHomebrewExecutableGate() {
        XCTAssertTrue(HomebrewServices.isHomebrewExecutable("/opt/homebrew/Cellar/postgresql@16/16.4/bin/postgres"))
        XCTAssertTrue(HomebrewServices.isHomebrewExecutable("/usr/local/opt/redis/bin/redis-server"))
        XCTAssertFalse(HomebrewServices.isHomebrewExecutable("/Applications/Postgres.app/Contents/Versions/16/bin/postgres"))
        XCTAssertFalse(HomebrewServices.isHomebrewExecutable(nil))
    }

    // MARK: - PID matching

    func testDirectPidMatch() async {
        let hit = await service().service(owning: 812)
        XCTAssertEqual(hit?.name, "postgresql@16")
    }

    func testAncestorPidMatch() async {
        // mysqld (950) is a child of mysqld_safe (900), which launchd started.
        let hit = await service(parents: [950: 900]).service(owning: 950)
        XCTAssertEqual(hit?.name, "mysql")
    }

    func testNoMatch() async {
        let hit = await service().service(owning: 4242)
        XCTAssertNil(hit)
    }

    // MARK: - Actions

    func testStopRunsBrewServicesStop() async {
        let log = ArgsLog()
        let result = await service(calls: log).perform(.stop, service: "postgresql@16")
        XCTAssertEqual(result, .ok)
        let all = await log.all
        XCTAssertEqual(all.last, ["services", "stop", "postgresql@16"])
    }

    func testRootServiceIsRefusedWithoutRunningBrew() async {
        guard getuid() != 0 else { return }
        let log = ArgsLog()
        let brew = service(calls: log)
        _ = await brew.services()                    // warm the cache
        let result = await brew.perform(.stop, service: "dnsmasq")
        XCTAssertEqual(result, .requiresRoot)
        let all = await log.all
        XCTAssertFalse(all.contains(["services", "stop", "dnsmasq"]))
    }

    func testFailureReportsStderr() async {
        let result = await service(exitCode: 1).perform(.restart, service: "redis")
        XCTAssertEqual(result, .failed("Error: boom"))
    }

    func testMissingCLI() async {
        let brew = HomebrewServices(cliPath: nil) { _, _, _ in
            XCTFail("must not run")
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        let list = await brew.services()
        XCTAssertTrue(list.isEmpty)
        let result = await brew.perform(.stop, service: "redis")
        XCTAssertEqual(result, .cliMissing)
    }

    // MARK: - Provider

    func testProviderSkipsNonHomebrewExecutables() async {
        let log = ArgsLog()
        let provider = HomebrewProvider(
            homebrew: service(calls: log),
            executablePath: { _ in "/usr/local/bin/node" }
        )
        let port = PortInfo(port: 3000, pid: 812, processName: "node",
                            user: "axel", protocolKind: .ipv4, firstSeenAt: Date())
        let e = await provider.enrich(port)
        XCTAssertNil(e.brewService)
        let all = await log.all
        XCTAssertTrue(all.isEmpty, "brew must not be called for non-Homebrew binaries")
    }

    func testProviderTagsBrewService() async {
        let provider = HomebrewProvider(
            homebrew: service(),
            executablePath: { _ in "/opt/homebrew/Cellar/postgresql@16/16.4/bin/postgres" }
        )
        let port = PortInfo(port: 5432, pid: 812, processName: "postgres",
                            user: "axel", protocolKind: .ipv4, firstSeenAt: Date())
        let e = await provider.enrich(port)
        XCTAssertEqual(e.brewService, "postgresql@16")
        XCTAssertEqual(e.managedServiceName, "postgresql@16")
        XCTAssertEqual(e.stopCommand, "brew services stop")
    }
}

private actor ArgsLog {
    var all: [[String]] = []
    func append(_ a: [String]) { all.append(a) }
}
