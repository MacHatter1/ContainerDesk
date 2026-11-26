import ContainerDeskCore
import Foundation
import Testing
@testable import ContainerDeskApp

struct DockerContainersTests {
    @MainActor @Test func sharedListKeepsOverlappingNamesAndIDsDistinctAcrossEnginesAndContexts() async throws {
        let store = DockerContainersStore(client: DockerFixture(), environment: [:])
        await store.refresh()
        let inventory = try #require(store.inventory)
        let item = try #require(inventory.containers.first)
        let apple = ResourceSummary(id: item.id, title: item.name, state: "running")
        let rows = ContainerListRow.rows(apple: [apple], docker: inventory)
        #expect(rows.map(\.summary.title) == ["web", "web"])
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.filter { $0.matches("Docker") }.map(\.docker?.container.id) == [item.id])
        #expect(rows.filter { $0.matches("Apple") }.map(\.id) == [ContainerListRow.appleID(item.id)])
        #expect(rows.last?.id != DockerContainerTarget.listID(item.id, on: .context("other")))
        #expect(ContainerListRow.rows(apple: [], docker: inventory).count == 1)
        #expect(ContainerListRow.rows(apple: [apple], docker: nil).first?.summary == apple)
    }

    @MainActor @Test func lifecycleUsesDockerWhileAppleIsUnavailableAndRecordsTheReviewedEndpoint() async throws {
        let docker = DockerFixture()
        let suite = "DockerContainersTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/missing/apple-container", forKey: "containerDesk.cliPath")
        let app = AppStore(defaults: defaults, dockerClient: docker)
        await app.refreshCapabilities()
        guard case .unavailable = app.capability(for: .containers) else {
            Issue.record("Expected the Apple CLI to be unavailable")
            return
        }
        await app.refreshContainerList()
        let inventory = try #require(app.dockerContainers.inventory)
        let item = try #require(inventory.containers.first)
        #expect(item.name == "web")
        #expect(item.actions == [.start, .remove])
        #expect(app.snapshots[.containers]?.items.isEmpty == true)

        let lease = try #require(app.runtimeOperations.beginLimitsChange("web"))
        defer { app.runtimeOperations.endLimitsChange(lease) }
        try await app.dockerContainers.perform(.start, on: item, endpoint: inventory.endpoint, app: app)
        let start = DockerContainerAction.start.request(for: item, on: inventory.endpoint)
        #expect(await docker.calls.contains(start.arguments))
        #expect(app.dockerContainers.inventory?.containers.first?.state == "running")
        let record = try #require(app.operations.first)
        #expect(record.commandPreview == start.preview(for: .docker))
        #expect(record.state == .succeeded && !record.canRetry)
        let count = await docker.calls.count
        await #expect(throws: DockerContainerError.self) {
            try await app.dockerContainers.perform(.remove, on: item, endpoint: inventory.endpoint, app: app)
        }
        #expect(await docker.calls.count == count)
    }

    @MainActor @Test func reviewKeepsItsContextAndARefreshInvalidatesOldTargets() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        let app = AppStore()
        await store.refresh()
        let first = try #require(store.inventory)
        let item = try #require(first.containers.first)
        await client.setContext("other")
        // The external context changed after the review opened but before the next poll.
        try await store.perform(.start, on: item, endpoint: first.endpoint, app: app)
        #expect(await client.calls.contains(["--context", "desktop-linux", "container", "start", "--", item.id]))
        #expect(store.inventory?.endpoint == .context("other"))
        let count = await client.calls.count
        await #expect(throws: RuntimeOperationError.self) {
            try await store.perform(.stop, on: item, endpoint: first.endpoint, app: app)
        }
        #expect(await client.calls.count == count)
    }

    @MainActor @Test func incompleteInventoryClearsTargetsAndRefreshRecovers() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: ["DOCKER_HOST": "unix:///test.sock"])
        await store.refresh()
        #expect(store.inventory?.endpoint == .environmentHost)
        let list = try #require(await client.calls.first)
        #expect(list.starts(with: ["container", "ls", "--all", "--no-trunc", "--format"]))
        for failure in [DockerFixture.Response.offline, .truncated, .malformed] {
            await client.setResponse(failure)
            await store.refresh(force: true)
            #expect(store.inventory == nil && store.loadError != nil)
        }
        await client.setResponse(.empty)
        await store.refresh(force: true)
        #expect(store.inventory?.containers == [])
        #expect(store.loadError == nil)
    }

    @MainActor @Test func runAndLogsUseLiteralArgumentsAndKeepOutputOutOfActivity() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: ["DOCKER_CONTEXT": "desktop-linux", "DOCKER_HOST": "unix:///test.sock"])
        let app = AppStore()
        await store.refresh()
        let inventory = try #require(store.inventory)
        let item = try #require(inventory.containers.first)
        var form = DockerRunConfiguration()
        form.image = " alpine:3.20 "
        form.name = "web"
        form.publishedPorts = "127.0.0.1:8080:80 9090:90/udp"
        form.command = #"my-app "two words" '$HOME' --token test-secret"#
        let id = try await store.run(form, endpoint: inventory.endpoint, app: app)
        #expect(id == item.id)
        let expected = ["--context", "desktop-linux", "container", "run", "--detach", "--name=web",
                        "--publish=127.0.0.1:8080:80", "--publish=9090:90/udp", "--", "alpine:3.20",
                        "my-app", "two words", "$HOME", "--token", "test-secret"]
        #expect(await client.calls.contains(expected))
        let logs = try await store.logs(for: item, endpoint: inventory.endpoint, app: app)
        #expect(logs.standardError == "diagnostic from fixture")
        #expect(await client.calls.contains(["--context", "desktop-linux", "container", "logs", "--tail", "200", "--timestamps", "--", id]))
        #expect(app.operations.count == 2)
        #expect(app.operations.allSatisfy { !$0.commandPreview.contains("test-secret") && $0.error == nil && !$0.canRetry })
        form.image = "--privileged"
        #expect(throws: DockerContainerError.self) { try form.request(on: inventory.endpoint) }
    }
}

private actor DockerFixture: ContainerClient {
    enum Response { case populated, empty, offline, truncated, malformed }
    private var response = Response.populated
    private var context = "desktop-linux"
    private var state = "exited"
    private let id = String(repeating: "a", count: 64)
    private(set) var calls: [[String]] = []
    func setContext(_ name: String) { context = name }
    func setResponse(_ response: Response) { self.response = response }

    func run(_ request: CommandRequest) throws -> CommandResult {
        let args = request.arguments
        calls.append(args)
        if args == ["context", "show"] { return result(context + "\n") }
        let command = args.first == "--context" ? args.dropFirst(2) : args[...]
        guard command.first == "container" else { throw DockerContainerError("Unexpected CLI request") }
        switch command.dropFirst().first {
        case "ls":
            let row = #"{"id":"\#(id)","name":"web","image":"nginx:alpine","state":"\#(state)","status":"fixture","networks":"bridge","ports":"80/tcp"}"#
            switch response {
            case .populated: return result(row + "\n")
            case .malformed: return result(row + "\n{")
            case .truncated: return result(row, truncated: true)
            case .offline: return result("", stderr: "Cannot connect to the Docker daemon", code: 1)
            case .empty: return result("")
            }
        case "start", "run": state = "running"; return result(id + "\n")
        case "logs": return result("", stderr: "diagnostic from fixture")
        default: throw DockerContainerError("Unexpected container command")
        }
    }

    private func result(_ output: String, stderr: String = "", code: Int32 = 0, truncated: Bool = false) -> CommandResult {
        CommandResult(standardOutput: output, standardError: stderr, exitCode: code,
                      terminationReason: .exit, duration: .zero, outputTruncated: truncated)
    }

    nonisolated func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
