import ContainerDeskCore
import Foundation
import Testing
@testable import ContainerDeskApp

struct DockerContainersTests {
    @MainActor @Test func sharedListKeepsOverlappingNamesAndIDsDistinctAcrossEnginesAndContexts() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        await store.refresh()
        let inventory = try #require(store.inventory)
        let item = try #require(inventory.containers.first)
        let apple = ResourceSummary(id: item.id, title: item.name, state: "running")
        let rows = ContainerListRow.rows(apple: [apple], docker: inventory)
        #expect(rows.map(\.summary.title) == ["web", "web"])
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.filter { $0.matches("Docker") }.map(\.docker?.container.id) == [item.id])
        #expect(rows.filter { $0.matches("Apple") }.map(\.id) == [ContainerListRow.appleID(item.id)])

        let originalID = DockerContainerTarget.listID(item.id, on: inventory.connection)
        await client.setContext("other")
        await store.refresh(force: true)
        let changed = try #require(store.inventory)
        #expect(changed.connection.endpoint == .context("other"))
        #expect(DockerContainerTarget.listID(item.id, on: changed.connection) != originalID)
        #expect(ContainerListRow.rows(apple: [], docker: changed).count == 1)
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
        try await app.dockerContainers.perform(.start, on: item, connection: inventory.connection, app: app)
        let start = DockerContainerAction.start.request(for: item, on: inventory.connection.endpoint)
        #expect(await docker.calls.contains(start.arguments))
        #expect(app.dockerContainers.inventory?.containers.first?.state == "running")
        let record = try #require(app.operations.first)
        #expect(record.commandPreview == start.preview(for: .docker))
        #expect(record.state == .succeeded && !record.canRetry)
        #expect(!record.commandPreview.contains("engine-"))
        let count = await docker.calls.count
        await #expect(throws: DockerContainerError.self) {
            try await app.dockerContainers.perform(.remove, on: item, connection: inventory.connection, app: app)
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
        // The external context changed after the review opened. The original named context remains explicit.
        try await store.perform(.start, on: item, connection: first.connection, app: app)
        #expect(await client.calls.contains(["--context", "desktop-linux", "container", "start", "--", item.id]))
        #expect(store.inventory?.connection.endpoint == .context("other"))
        let count = await client.calls.count
        await #expect(throws: RuntimeOperationError.self) {
            try await store.perform(.stop, on: item, connection: first.connection, app: app)
        }
        #expect(await client.calls.count == count)
    }

    @MainActor @Test func inventoryRequiresStableEndpointAndEngineObservations() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        await client.holdNextList()
        let refresh = Task { await store.refresh() }
        await client.waitForListPause()
        await client.setContextEndpoint(host: "ssh://docker@other.example", skipTLSVerify: true)
        await client.resumeList()
        await refresh.value
        #expect(store.inventory == nil)
        #expect(store.loadError?.contains("connection changed") == true)

        await client.setContextEndpoint(host: "unix:///var/run/docker.sock", skipTLSVerify: false)
        await store.refresh(force: true)
        #expect(store.inventory != nil)
        await client.holdNextList()
        let engineChange = Task { await store.refresh(force: true) }
        await client.waitForListPause()
        await client.setDaemonID("engine-replaced")
        await client.resumeList()
        await engineChange.value
        #expect(store.inventory == nil)

        await store.refresh(force: true)
        #expect(store.inventory != nil)
        let inspect = await client.calls.filter { $0.contains("inspect") }
        #expect(inspect.contains(["--context", "desktop-linux", "context", "inspect", "--format", #"{{json (index .Endpoints "docker")}}"#, "--", "desktop-linux"]))
    }

    @MainActor @Test func unavailableOrMalformedEngineIdentityFailsSafely() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        for response in [DockerFixture.IdentityResponse.empty, .malformed, .offline, .truncated] {
            await client.setIdentityResponse(response)
            await store.refresh(force: true)
            #expect(store.inventory == nil)
            #expect(store.loadError != nil)
            #expect(store.loadError?.contains("private fixture diagnostic") == false)
        }
        await client.setIdentityResponse(.valid)
        await store.refresh(force: true)
        #expect(store.inventory != nil)
    }

    @MainActor @Test func incompleteInventoryClearsTargetsAndRefreshRecovers() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: ["DOCKER_HOST": "unix:///test.sock"])
        await store.refresh()
        #expect(store.inventory?.connection.endpoint == .environmentHost)
        for failure in [DockerFixture.ListResponse.offline, .truncated, .malformed] {
            await client.setListResponse(failure)
            await store.refresh(force: true)
            #expect(store.inventory == nil && store.loadError != nil)
        }
        await client.setListResponse(.empty)
        await store.refresh(force: true)
        #expect(store.inventory?.containers == [])
        #expect(store.loadError == nil)
    }

    @MainActor @Test func staleConnectionBlocksRunLifecycleAndLogsBeforeActivity() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        let app = AppStore()
        await store.refresh()
        let inventory = try #require(store.inventory)
        let item = try #require(inventory.containers.first)
        await client.setContextEndpoint(host: "ssh://docker@changed.example", skipTLSVerify: false)
        await #expect(throws: DockerContainerError.self) {
            try await store.logs(for: item, connection: inventory.connection, app: app)
        }
        await client.setContextEndpoint(host: "unix:///var/run/docker.sock", skipTLSVerify: false)
        await client.setContextEndpoint(host: "unix:///var/run/docker.sock", skipTLSVerify: true)
        await #expect(throws: DockerContainerError.self) {
            try await store.logs(for: item, connection: inventory.connection, app: app)
        }
        await client.setContextEndpoint(host: "unix:///var/run/docker.sock", skipTLSVerify: false)
        await client.setDaemonID("replacement-engine") // same context name and host, new daemon identity

        var form = DockerRunConfiguration()
        form.image = "alpine:3.20"
        await #expect(throws: DockerContainerError.self) {
            try await store.run(form, connection: inventory.connection, app: app)
        }
        await #expect(throws: DockerContainerError.self) {
            try await store.perform(.start, on: item, connection: inventory.connection, app: app)
        }
        await #expect(throws: DockerContainerError.self) {
            try await store.logs(for: item, connection: inventory.connection, app: app)
        }
        #expect(await client.workloadCalls.isEmpty)
        #expect(app.operations.isEmpty)
    }

    @MainActor @Test func mutationRechecksInventoryAfterSuspendedConnectionProbe() async throws {
        let client = DockerFixture()
        let store = DockerContainersStore(client: client, environment: [:])
        let app = AppStore()
        await store.refresh()
        let old = try #require(store.inventory)
        let item = try #require(old.containers.first)
        await client.holdNextInfo()
        let action = Task { try await store.perform(.start, on: item, connection: old.connection, app: app) }
        await client.waitForInfoPause()
        await client.setDaemonID("replacement-engine")
        await store.refresh(force: true)
        await client.resumeInfo()
        await #expect(throws: RuntimeOperationError.self) { try await action.value }
        #expect(store.inventory?.connection != old.connection)
        #expect(await client.workloadCalls.isEmpty)
        #expect(app.operations.isEmpty)
    }

    @MainActor @Test func hostAndContextEnvironmentSelectorsKeepTheirDockerRouting() async throws {
        let hostClient = DockerFixture()
        let hostStore = DockerContainersStore(client: hostClient,
                                               environment: ["DOCKER_HOST": "unix:///test.sock", "DOCKER_TLS_VERIFY": "1"])
        await hostStore.refresh()
        let hostInventory = try #require(hostStore.inventory)
        #expect(hostInventory.connection.endpoint == .environmentHost)
        #expect(await hostClient.calls.contains(["info", "--format", "{{.ID}}" ]))
        #expect(!(await hostClient.calls.contains { $0.contains("inspect") }))

        let contextClient = DockerFixture()
        await contextClient.setContextEndpoint(host: "tcp://docker.example:2376", skipTLSVerify: true)
        let contextStore = DockerContainersStore(client: contextClient,
                                                  environment: ["DOCKER_CONTEXT": "desktop-linux", "DOCKER_HOST": "unix:///ignored.sock"])
        await contextStore.refresh()
        let contextInventory = try #require(contextStore.inventory)
        #expect(contextInventory.connection.endpoint == .context("desktop-linux"))
        #expect(await contextClient.calls.contains(["--context", "desktop-linux", "info", "--format", "{{.ID}}" ]))
        #expect(await contextClient.calls.contains(["--context", "desktop-linux", "container", "ls", "--all", "--no-trunc", "--format",
                                                     #"{"id":{{json .ID}},"name":{{json .Names}},"image":{{json .Image}},"state":{{json .State}},"status":{{json .Status}},"ports":{{json .Ports}},"networks":{{json .Networks}}}"#]))
    }

    @MainActor @Test func runAndLogsUseLiteralArgumentsAndKeepIdentityOutOfActivity() async throws {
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
        let id = try await store.run(form, connection: inventory.connection, app: app)
        #expect(id == item.id)
        let expected = ["--context", "desktop-linux", "container", "run", "--detach", "--name=web",
                        "--publish=127.0.0.1:8080:80", "--publish=9090:90/udp", "--", "alpine:3.20",
                        "my-app", "two words", "$HOME", "--token", "test-secret"]
        #expect(await client.calls.contains(expected))
        let logs = try await store.logs(for: item, connection: inventory.connection, app: app)
        #expect(logs.standardError == "diagnostic from fixture")
        #expect(await client.calls.contains(["--context", "desktop-linux", "container", "logs", "--tail", "200", "--timestamps", "--", id]))
        #expect(app.operations.count == 2)
        #expect(app.operations.allSatisfy { !$0.commandPreview.contains("test-secret") && !$0.commandPreview.contains("engine-") && $0.error == nil && !$0.canRetry })
        #expect(!app.operations.contains { $0.commandPreview.contains("info") || $0.commandPreview.contains("context inspect") })
        form.image = "--privileged"
        #expect(throws: DockerContainerError.self) { try form.request(on: inventory.connection.endpoint) }
    }
}

extension DockerContainersTests {
    @MainActor @Test func statsPollingSamplesRunningContainersUntilTheLastWindowLeaves() async throws {
        let client = DockerFixture()
        await client.setRunning()
        let store = DockerContainersStore(client: client, environment: [:])
        await store.refresh()
        let id = try #require(store.inventory?.containers.first?.id)

        store.setStatsPolling(true, forWindow: "first")
        store.setStatsPolling(true, forWindow: "second")
        for _ in 0..<200 where store.stats.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.stats[id] == DockerContainerStats(id: id, cpuPercent: 50, memoryUsageBytes: 134_217_728, memoryLimitBytes: 536_870_912))
        #expect(store.engineCPUCount == 4)
        #expect(await client.calls.contains(["--context", "desktop-linux", "container", "stats", "--no-stream", "--no-trunc",
                                             "--format", #"{"id":{{json .ID}},"cpu":{{json .CPUPerc}},"memory":{{json .MemUsage}}}"#, "--", id]))

        // Closing one window keeps the other's gauges live; closing the last one stops polling.
        store.setStatsPolling(false, forWindow: "first")
        #expect(store.isPollingStats)
        store.setStatsPolling(false, forWindow: "second")
        #expect(!store.isPollingStats)

        store.setStatsPolling(true, forWindow: "first")
        await store.shutdownStats()
        #expect(!store.isPollingStats)
        let callsAfterShutdown = await client.statsCalls
        store.setStatsPolling(true, forWindow: "first")
        #expect(!store.isPollingStats)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await client.statsCalls == callsAfterShutdown)
    }
}

actor DockerFixture: ContainerClient {
    enum IdentityResponse { case valid, empty, malformed, offline, truncated }
    enum ListResponse { case populated, empty, malformed, offline, truncated }
    private var identityResponse = IdentityResponse.valid
    private var listResponse = ListResponse.populated
    private var context = "desktop-linux"
    private var host = "unix:///var/run/docker.sock"
    private var skipTLSVerify = false
    private var daemonID = "engine-one"
    private var state = "exited"
    private let id = String(repeating: "a", count: 64)
    private var listGateRequested = false
    private var infoGateRequested = false
    private var listPaused: CheckedContinuation<Void, Never>?
    private var infoPaused: CheckedContinuation<Void, Never>?
    private var listWaiter: CheckedContinuation<Void, Never>?
    private var infoWaiter: CheckedContinuation<Void, Never>?
    private(set) var calls: [[String]] = []
    private(set) var statsCalls = 0
    func setRunning() { state = "running" }
    var workloadCalls: [[String]] {
        calls.filter { $0.contains(where: { ["run", "start", "stop", "restart", "pause", "unpause", "rm", "logs"].contains($0) }) }
    }

    func setContext(_ name: String) { context = name }
    func setContextEndpoint(host: String, skipTLSVerify: Bool) { self.host = host; self.skipTLSVerify = skipTLSVerify }
    func setDaemonID(_ id: String) { daemonID = id }
    func setIdentityResponse(_ response: IdentityResponse) { identityResponse = response }
    func setListResponse(_ response: ListResponse) { listResponse = response }

    func holdNextList() { listGateRequested = true }
    func holdNextInfo() { infoGateRequested = true }
    func waitForListPause() async {
        if listPaused != nil { return }
        await withCheckedContinuation { listWaiter = $0 }
    }
    func waitForInfoPause() async {
        if infoPaused != nil { return }
        await withCheckedContinuation { infoWaiter = $0 }
    }
    func resumeList() { listPaused?.resume(); listPaused = nil }
    func resumeInfo() { infoPaused?.resume(); infoPaused = nil }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        let args = request.arguments
        calls.append(args)
        if args == ["context", "show"] { return result(context + "\n") }
        let command = args.first == "--context" ? Array(args.dropFirst(2)) : args
        if command.first == "context" && command.dropFirst().first == "inspect" {
            let json = #"{"Host":"\#(host)","SkipTLSVerify":\#(skipTLSVerify)}"#
            return result(json + "\n")
        }
        if command == ["info", "--format", "{{.NCPU}}"] { return result("4\n") }
        if command.first == "info" {
            let identity = daemonID
            if infoGateRequested {
                infoGateRequested = false
                if let waiter = infoWaiter { infoWaiter = nil; waiter.resume() }
                await withCheckedContinuation { infoPaused = $0 }
            }
            switch identityResponse {
            case .valid: return result(identity + "\n")
            case .empty: return result("\n")
            case .malformed: return result("two words\n")
            case .offline: return result("", stderr: "private fixture diagnostic", code: 1)
            case .truncated: return result(identity, truncated: true)
            }
        }
        guard command.first == "container" else { throw DockerContainerError("Unexpected CLI request") }
        switch command.dropFirst().first {
        case "ls":
            if listGateRequested {
                listGateRequested = false
                if let waiter = listWaiter { listWaiter = nil; waiter.resume() }
                await withCheckedContinuation { listPaused = $0 }
            }
            let row = #"{"id":"\#(id)","name":"web","image":"nginx:alpine","state":"\#(state)","status":"fixture","networks":"bridge","ports":"80/tcp"}"#
            switch listResponse {
            case .populated: return result(row + "\n")
            case .malformed: return result(row + "\n{")
            case .truncated: return result(row, truncated: true)
            case .offline: return result("", stderr: "private fixture diagnostic", code: 1)
            case .empty: return result("")
            }
        case "start", "run": state = "running"; return result(id + "\n")
        case "stats":
            statsCalls += 1
            return result(#"{"id":"\#(id)","cpu":"50.00%","memory":"128MiB / 512MiB"}"# + "\n")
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
