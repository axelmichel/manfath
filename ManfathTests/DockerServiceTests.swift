import XCTest
@testable import ManfathCore

final class DockerServiceTests: XCTestCase {

    // MARK: - Port parsing

    func testParsePortsDeduplicatesIPv4AndIPv6() {
        XCTAssertEqual(
            DockerService.parsePorts("0.0.0.0:5432->5432/tcp, :::5432->5432/tcp"),
            [5432]
        )
    }

    func testParsePortsExpandsRangesAndSkipsUnpublished() {
        XCTAssertEqual(
            DockerService.parsePorts("127.0.0.1:8080-8081->80-81/tcp, 6379/tcp"),
            [8080, 8081]
        )
    }

    func testParsePortsSkipsUDP() {
        XCTAssertEqual(
            DockerService.parsePorts("0.0.0.0:53->53/udp, 0.0.0.0:8053->8053/tcp"),
            [8053]
        )
    }

    func testParsePortsEmpty() {
        XCTAssertEqual(DockerService.parsePorts(""), [])
    }

    // MARK: - ps output

    func testParsePsOutputReadsComposeLabels() {
        let line = #"{"ID":"abc123","Image":"postgres:16-alpine","Names":"lightbox-db-1","Ports":"0.0.0.0:5432->5432/tcp","Labels":"com.docker.compose.project=lightbox,com.docker.compose.service=db","State":"running"}"#
        let containers = DockerService.parsePsOutput(line + "\n")
        XCTAssertEqual(containers, [
            DockerContainer(
                id: "abc123",
                name: "lightbox-db-1",
                image: "postgres:16-alpine",
                composeProject: "lightbox",
                composeService: "db",
                hostPorts: [5432]
            ),
        ])
    }

    func testParsePsOutputIgnoresGarbage() {
        XCTAssertTrue(DockerService.parsePsOutput("Cannot connect to the Docker daemon\n").isEmpty)
    }

    // MARK: - Backend detection

    func testBackendDetection() {
        XCTAssertTrue(DockerService.isDockerBackend(processName: "com.docker.backend"))
        XCTAssertTrue(DockerService.isDockerBackend(processName: "com.docke"))
        XCTAssertTrue(DockerService.isDockerBackend(processName: "OrbStack Helper"))
        XCTAssertTrue(DockerService.isDockerBackend(processName: "limactl"))
        XCTAssertFalse(DockerService.isDockerBackend(processName: "node"))
        XCTAssertFalse(DockerService.isDockerBackend(processName: "postgres"))
    }

    // MARK: - Caching & actions

    func testContainersAreCachedWithinTTL() async {
        let calls = Counter()
        let service = DockerService(cliPath: "/fake/docker", cacheTTL: 60) { _, _, _ in
            await calls.increment()
            return .init(exitCode: 0, stdout: #"{"ID":"1","Names":"web","Image":"nginx","Ports":"0.0.0.0:8080->80/tcp"}"#, stderr: "")
        }
        _ = await service.containers()
        let hit = await service.container(publishing: 8080)
        XCTAssertEqual(hit?.name, "web")
        let n = await calls.value
        XCTAssertEqual(n, 1)
    }

    func testMissingCLIYieldsEmptyListAndCliMissing() async {
        let service = DockerService(cliPath: nil) { _, _, _ in
            XCTFail("must not run")
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        let list = await service.containers()
        XCTAssertTrue(list.isEmpty)
        let result = await service.perform(.stop, container: "web")
        XCTAssertEqual(result, .cliMissing)
    }

    func testPerformPassesActionAndReportsStderr() async {
        let seen = ArgsBox()
        let service = DockerService(cliPath: "/fake/docker") { _, args, _ in
            await seen.set(args)
            return .init(exitCode: 1, stdout: "", stderr: "Error: No such container: web\n")
        }
        let result = await service.perform(.restart, container: "web")
        XCTAssertEqual(result, .failed("Error: No such container: web"))
        let args = await seen.args
        XCTAssertEqual(args, ["restart", "web"])
    }

    // MARK: - Provider + classification

    func testProviderOnlyEnrichesBackendProcesses() async {
        let service = DockerService(cliPath: "/fake/docker") { _, _, _ in
            .init(exitCode: 0, stdout: #"{"ID":"1","Names":"cache","Image":"redis:7","Ports":"0.0.0.0:6379->6379/tcp"}"#, stderr: "")
        }
        let provider = DockerProvider(docker: service)

        let backend = PortInfo(port: 6379, pid: 1, processName: "com.docker.backend",
                               user: "me", protocolKind: .ipv4, firstSeenAt: Date())
        let e = await provider.enrich(backend)
        XCTAssertEqual(e.dockerContainer, "cache")
        XCTAssertEqual(e.dockerImage, "redis:7")

        let native = PortInfo(port: 6379, pid: 2, processName: "redis-server",
                              user: "me", protocolKind: .ipv4, firstSeenAt: Date())
        let n = await provider.enrich(native)
        XCTAssertNil(n.dockerContainer)
    }

    func testClassifyContainer() {
        XCTAssertEqual(CategoryClassifier.classifyContainer(image: "docker.io/library/postgres:16", framework: nil), .database)
        XCTAssertEqual(CategoryClassifier.classifyContainer(image: "redis/redis-stack-server:latest", framework: nil), .database)
        XCTAssertEqual(CategoryClassifier.classifyContainer(image: "nginx:alpine", framework: nil), .unknown)
        XCTAssertEqual(CategoryClassifier.classifyContainer(image: "my-app", framework: .nextjs), .devServer)
    }
}

private actor Counter {
    var value = 0
    func increment() { value += 1 }
}

private actor ArgsBox {
    var args: [String] = []
    func set(_ a: [String]) { args = a }
}
