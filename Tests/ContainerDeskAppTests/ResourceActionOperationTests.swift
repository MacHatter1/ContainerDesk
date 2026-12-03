import ContainerDeskCore
import Foundation
import Testing
@testable import ContainerDeskApp

struct ResourceActionOperationTests {
    @MainActor @Test func selectedActionsPreserveExactOptionLookingIDsAndRefresh() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let target = ResourceSummary(id: "--all", title: "Reviewed Web")
        for kind in [ResourceActionKind.start, .stop] {
            await fixture.client.reset()
            await operation.perform(review(kind, store: fixture.store, resources: [target]), using: fixture.store)
            #expect(await fixture.client.requests() == [[kind.rawValue, "--", "--all"]])
            #expect(await fixture.client.listRequests().count == 2)
            #expect(operation.failure == nil)
            #expect(operation.notice?.message.contains("Reviewed Web") == true)
            #expect(operation.notice?.message.contains("--all") == true)
            #expect(operation.activeReview == nil)
        }
        #expect(fixture.store.snapshots[.containers]?.state == .loaded)
        operation.clearResult()
        #expect(operation.notice == nil)
        #expect(operation.failure == nil)
    }

    @MainActor @Test func stopAllUsesOnlyCapturedRunningIDsAndReportsPartialFailure() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let targets = [ResourceSummary(id: "first", title: "First", state: "running"), ResourceSummary(id: "--all", title: "Second", state: "running")]
        let plan = review(.stopAll, store: fixture.store, resources: targets)
        #expect(plan.requiresConfirmation)
        #expect(plan.confirmationMessage.contains("first"))
        #expect(plan.confirmationMessage.contains("--all"))
        #expect(plan.progressMessage.contains("2"))
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests() == [["stop", "--", "first", "--all"]])
        #expect(await fixture.client.listRequests().count == 2)
        #expect(operation.notice?.message.contains("2") == true)

        await fixture.client.reset(failing: "stop")
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests() == [["stop", "--", "first", "--all"]])
        #expect(operation.notice == nil)
        #expect(operation.failure?.contains("may already have stopped") == true)
        #expect(operation.failure?.contains("Command refused") == true)
    }

    @MainActor @Test func restartOrdersStopBeforeStartAndRefreshesOnEitherFailure() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.restart, store: fixture.store)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests() == [["stop", "--", "web"], ["start", "--", "web"]])
        #expect(await fixture.client.listRequests().count == 3)
        #expect(operation.notice?.title == "Container Restarted")
        for failure in ["stop", "start"] {
            await fixture.client.reset(failing: failure)
            await operation.perform(plan, using: fixture.store)
            let mutations = await fixture.client.requests().filter { ["stop", "start"].contains($0.first ?? "") }
            #expect(mutations == (failure == "stop" ? [["stop", "--", "web"]] : [["stop", "--", "web"], ["start", "--", "web"]]))
            #expect(await fixture.client.listRequests().count == (failure == "stop" ? 2 : 3))
            #expect(operation.notice == nil)
            #expect(operation.failure?.contains("Command refused") == true)
            if failure == "start" { #expect(operation.failure?.contains("was stopped") == true) }
        }
    }

    @MainActor @Test func staleRuntimeBetweenRestartPhasesPreventsStart() async throws {
        let fixture = try makeStore(holdFirst: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.restart, store: fixture.store)
        let task = Task { await operation.perform(plan, using: fixture.store) }
        defer { Task { await fixture.client.release() } }
        await fixture.client.waitUntilStarted()
        fixture.store.cliPath = "/missing/changed-container-cli"
        await fixture.client.release()
        await task.value
        #expect(await fixture.client.requests() == [["stop", "--", "web"]])
        #expect(operation.failure?.contains(RuntimeOperationError.runtimeChanged.localizedDescription) == true)
        #expect(operation.failure?.contains("was stopped") == true)
        #expect(operation.notice == nil)
        #expect(!operation.isRunning)
    }

    @MainActor @Test func deletionUsesSupportedPrefixesAndTypeSpecificConsequences() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let cases: [(ContainerSection, [String], String)] = [
            (.containers, ["delete"], "writable layer"), (.images, ["image", "delete"], "local image"),
            (.volumes, ["volume", "delete"], "permanently deleted"), (.networks, ["network", "delete"], "network configuration"),
            (.machines, ["machine", "delete"], "cannot be undone"),
        ]
        for (section, prefix, consequence) in cases {
            await fixture.client.reset()
            let plan = review(.delete, section: section, store: fixture.store, resources: [ResourceSummary(id: " --force ", title: "Reviewed")])
            #expect(plan.requiresConfirmation)
            #expect(plan.confirmationMessage.contains(consequence))
            #expect(plan.confirmationMessage.contains("Reviewed"))
            await operation.perform(plan, using: fixture.store)
            #expect(await fixture.client.requests().first == prefix + ["--", " --force "])
            #expect(operation.failure == nil)
            #expect(operation.notice != nil)
        }
    }

    @MainActor @Test func archiveActionsPreservePathsWithSpacesAndProtectedImageIDs() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let archive = URL(fileURLWithPath: "/tmp/archive directory/--all.tar")
        let load = review(.load, section: .images, store: fixture.store, resources: [], archiveURL: archive)
        #expect(!load.requiresConfirmation)
        #expect(load.progressMessage.contains("--all.tar"))
        await operation.perform(load, using: fixture.store)
        #expect(await fixture.client.requests().first == ["image", "load", "--input", archive.path])
        #expect(operation.notice?.title == "Image Archive Loaded")
        await fixture.client.reset()
        let save = review(.save, section: .images, store: fixture.store, resources: [ResourceSummary(id: "--all", title: "Reviewed Image")], archiveURL: archive)
        #expect(!save.requiresConfirmation)
        #expect(save.progressMessage.contains("Reviewed Image"))
        await operation.perform(save, using: fixture.store)
        #expect(await fixture.client.requests().first == ["image", "save", "--output", archive.path, "--", "--all"])
        #expect(operation.failure == nil)
        #expect(operation.notice?.title == "Image Archive Saved")
        await fixture.client.reset()
        let platformSave = review(.save, section: .images, store: fixture.store, resources: [
            ResourceSummary(id: "redis:7.2.4-alpine", title: "Redis", details: .init(platform: "linux/arm64/v8"))
        ], archiveURL: archive)
        await operation.perform(platformSave, using: fixture.store)
        #expect(await fixture.client.requests().first == ["image", "save", "--platform", "linux/arm64/v8", "--output", archive.path, "--", "redis:7.2.4-alpine"])
        #expect(operation.failure == nil)
    }

    @MainActor @Test func invalidScopesRuntimeAndLimitsRejectBeforeAnyCLI() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let target = ResourceSummary(id: "web", title: "Web", state: "running")
        let invalidPlans = [
            review(.stop, store: fixture.store, resources: []),
            review(.start, store: fixture.store, resources: [target, target]),
            review(.restart, section: .machines, store: fixture.store),
            review(.delete, section: .registries, store: fixture.store),
            review(.prune, section: .images, store: fixture.store),
            review(.stopAll, store: fixture.store, resources: []),
            review(.stopAll, store: fixture.store, resources: [target, target]),
            review(.stopAll, store: fixture.store, resources: [.init(id: "web", title: "Web", state: "stopped")]),
            review(.stop, store: fixture.store, resources: [.init(id: " \n", title: "Empty")]),
            review(.load, section: .images, store: fixture.store, resources: []),
            review(.save, section: .images, store: fixture.store),
            review(.load, section: .images, store: fixture.store, resources: [], archiveURL: URL(string: "https://example.com/image.tar")),
        ]
        for plan in invalidPlans {
            await operation.perform(plan, using: fixture.store)
            #expect(operation.failure != nil)
            #expect(operation.notice == nil)
        }
        let token = try #require(fixture.store.runtimeOperations.beginLimitsChange("other"))
        await operation.perform(review(.stop, store: fixture.store), using: fixture.store)
        #expect(operation.failure == RuntimeOperationError.limitsInProgress.localizedDescription)
        fixture.store.runtimeOperations.endLimitsChange(token)
        let stalePlan = review(.stop, store: fixture.store)
        fixture.store.cliPath = "/missing/changed-container-cli"
        await operation.perform(stalePlan, using: fixture.store)
        #expect(operation.failure == RuntimeOperationError.runtimeChanged.localizedDescription)
        #expect(await fixture.client.requests().isEmpty)
        #expect(fixture.store.operations.isEmpty)
    }

    @MainActor @Test func duplicateSubmissionRetainsFirstReviewAndOneCommand() async throws {
        let fixture = try makeStore(holdFirst: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let first = review(.stop, store: fixture.store)
        let task = Task { await operation.perform(first, using: fixture.store) }
        defer { Task { await fixture.client.release() } }
        await fixture.client.waitUntilStarted()
        #expect(operation.isRunning)
        #expect(operation.activeReview?.id == first.id)
        await operation.perform(review(.start, store: fixture.store), using: fixture.store)
        #expect(operation.activeReview?.id == first.id)
        #expect(await fixture.client.requests() == [["stop", "--", "web"]])
        await fixture.client.release()
        await task.value
        #expect(!operation.isRunning)
        #expect(operation.notice?.title == "Container Stopped")
    }

    @MainActor @Test(arguments: [ContainerSection.containers, .images, .volumes, .networks, .machines])
    func unchangedIdentityAllowsSelectedDelete(_ section: ContainerSection) async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let id = section == .images ? "demo:stable" : "resource"
        let plan = review(.delete, section: section, store: fixture.store, resources: [.init(id: id, title: "Reviewed")])
        await fixture.client.setListResponse(inventoryJSON(section: section, id: id, identity: plan.resources[0].instanceIdentity!), section: section)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests().count == 1)
        #expect(operation.failure == nil)
        #expect(await fixture.client.listRequests().count == 2)
    }

    @MainActor @Test(arguments: [ContainerSection.containers, .images, .volumes, .networks, .machines])
    func replacementIdentityRejectsSelectedDelete(_ section: ContainerSection) async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let id = section == .images ? "demo:stable" : "resource"
        let plan = review(.delete, section: section, store: fixture.store, resources: [.init(id: id, title: "Reviewed")])
        let changed: ResourceInstanceIdentity = section == .images
            ? .imageDescriptorDigest("sha256:\(String(repeating: "e", count: 64))")
            : .creationTime(seconds: 1_700_000_001, nanoseconds: 0, fractionalDigits: 0)
        await fixture.client.setListResponse(inventoryJSON(section: section, id: id, identity: changed), section: section)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure?.contains("Refresh the list and review") == true)
        #expect(fixture.store.operations.isEmpty)
    }

    @MainActor @Test func imageRetagWithSameARMVariantStillRejectsChangedIndex() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let arm = String(repeating: "a", count: 64)
        let target = ResourceSummary(id: "demo:stable", title: "demo", details: .init(platform: "linux/arm64", digest: "sha256:\(arm)"))
        let plan = review(.delete, section: .images, store: fixture.store, resources: [target])
        let json = "[{\"id\":\"demo:stable\",\"configuration\":{\"name\":\"demo:stable\",\"descriptor\":{\"digest\":\"sha256:\(String(repeating: "e", count: 64))\"}},\"variants\":[{\"digest\":\"sha256:\(arm)\",\"platform\":{\"os\":\"linux\",\"architecture\":\"arm64\"}}]}]"
        await fixture.client.setListResponse(json, section: .images)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure != nil)
    }

    @MainActor @Test func stopAllRejectsTheWholeBatchWhenOneMemberChanged() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.stopAll, store: fixture.store, resources: [.init(id: "first", title: "First", state: "running"), .init(id: "second", title: "Second", state: "running")])
        let json = """
        [{"id":"first","configuration":{"name":"first","creationDate":"2023-11-14T22:13:20Z"}},
         {"id":"second","configuration":{"name":"second","creationDate":"2023-11-14T22:13:21Z"}}]
        """
        await fixture.client.setListResponse(json, section: .containers)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure != nil)
    }

    @MainActor @Test func restartRevalidatesBeforeStartAndPreservesPartialResult() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.restart, store: fixture.store)
        let unchanged = inventoryJSON(section: .containers, id: "web", identity: plan.resources[0].instanceIdentity!)
        let replacement = inventoryJSON(section: .containers, id: "web", identity: .creationTime(seconds: 1_700_000_001, nanoseconds: 0, fractionalDigits: 0))
        await fixture.client.setListResponses([unchanged, replacement], section: .containers)
        await operation.perform(plan, using: fixture.store)
        #expect(await fixture.client.requests() == [["stop", "--", "web"]])
        #expect(operation.failure?.contains("was stopped, but could not be started") == true)
        #expect(operation.failure?.contains("Refresh the list and review") == true)
        #expect(await fixture.client.listRequests().count == 3)
    }

    @MainActor @Test(arguments: [false, true])
    func stackRejectsAReplacementBeforeEitherRestartPhase(replacedAfterStop: Bool) async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let identity = ResourceInstanceIdentity.creationTime(seconds: 1_700_000_000, nanoseconds: 0, fractionalDigits: 0)
        let workspace = StackWorkspace(id: "stack", title: "Web", grouping: .managed(stackID: UUID()),
            containers: [.init(id: "web", title: "Web", state: "running", instanceIdentity: identity)],
            runningCount: 1, stoppedCount: 0, otherCount: 0)
        let plan = StackWorkspaceFeatureView.PendingStackAction(action: .restart, workspace: workspace,
            runtimeScope: fixture.store.managedStacks.runtimeScope, runtime: fixture.store.captureReviewedRuntime())
        let original = inventoryJSON(section: .containers, id: "web", identity: identity)
        let replacement = inventoryJSON(section: .containers, id: "web",
            identity: .creationTime(seconds: 1_700_000_001, nanoseconds: 0, fractionalDigits: 0))
        await fixture.client.setListResponses(replacedAfterStop ? [original, replacement] : [replacement], section: .containers)
        await #expect(throws: ResourceActionPreflightError.self) { try await plan.executeCommands(using: fixture.store) {} }
        #expect(await fixture.client.requests() == (replacedAfterStop ? [["stop", "--", "web"]] : []))
        #expect(fixture.store.operations.count == (replacedAfterStop ? 1 : 0))
    }

    @MainActor @Test func missingDuplicateAndUnreadableFreshInventoriesRejectBeforeDispatch() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.stop, store: fixture.store)
        for json in ["[]", "[{\"id\":\"web\",\"configuration\":{\"creationDate\":721692800}},{\"id\":\"web\",\"configuration\":{\"creationDate\":721692800}}]", "not-json"] {
            await fixture.client.reset()
            await fixture.client.setListResponse(json, section: .containers)
            await operation.perform(plan, using: fixture.store)
            #expect(await fixture.client.requests().isEmpty)
            #expect(operation.failure?.contains("Refresh the list and review") == true)
            #expect(fixture.store.operations.isEmpty)
        }
    }

    @MainActor @Test func failedFreshInventoryReadRejectsBeforeDispatch() async throws {
        let fixture = try makeStore()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        await fixture.client.failList(section: .containers)
        await operation.perform(review(.stop, store: fixture.store), using: fixture.store)
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure?.contains("Refresh the list and review") == true)
        #expect(fixture.store.operations.isEmpty)
    }

    @MainActor @Test func runtimeChangeDuringFreshReadRejectsBeforeDispatch() async throws {
        let fixture = try makeStore(holdList: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.stop, store: fixture.store)
        let task = Task { await operation.perform(plan, using: fixture.store) }
        await fixture.client.waitUntilListStarted()
        fixture.store.cliPath = "/missing/changed-container-cli"
        await fixture.client.releaseList()
        await task.value
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure == RuntimeOperationError.runtimeChanged.localizedDescription)
        #expect(fixture.store.operations.isEmpty)
    }

    @MainActor @Test func cancellationDuringFreshReadDoesNotDispatchOrRecordActivity() async throws {
        let fixture = try makeStore(holdList: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let operation = ResourceActionOperation()
        let plan = review(.stop, store: fixture.store)
        let task = Task { await operation.perform(plan, using: fixture.store) }
        await fixture.client.waitUntilListStarted()
        task.cancel()
        await fixture.client.releaseList()
        await task.value
        #expect(await fixture.client.requests().isEmpty)
        #expect(operation.failure?.contains("cancelled before") == true)
        #expect(fixture.store.operations.isEmpty)
    }

    @MainActor private func review(_ kind: ResourceActionKind, section: ContainerSection = .containers, store: AppStore, resources: [ResourceSummary] = [.init(id: "web", title: "Web")], archiveURL: URL? = nil) -> ResourceActionOperation.Review {
        let identity: ResourceInstanceIdentity = section == .images
            ? .imageDescriptorDigest("sha256:\(String(repeating: "d", count: 64))")
            : .creationTime(seconds: 1_700_000_000, nanoseconds: 0, fractionalDigits: 0)
        let reviewed = resources.map { resource in
            ResourceSummary(id: resource.id, title: resource.title, subtitle: resource.subtitle, state: resource.state, details: resource.details, instanceIdentity: resource.instanceIdentity ?? identity)
        }
        return .init(kind: kind, section: section, resources: reviewed, runtime: store.captureReviewedRuntime(), archiveURL: archiveURL)
    }

    @MainActor private func makeStore(holdFirst: Bool = false, holdList: Bool = false) throws -> (store: AppStore, client: ResourceActionTestClient, defaults: UserDefaults, suite: String) {
        let suite = "ResourceActionOperationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        // Disable native reads; every resource refresh stays on this injected mock.
        defaults.set("/missing/container-cli", forKey: "containerDesk.cliPath")
        let client = ResourceActionTestClient(holdFirst: holdFirst, holdList: holdList)
        return (AppStore(client: client, defaults: defaults), client, defaults, suite)
    }

    private func inventoryJSON(section: ContainerSection, id: String, identity: ResourceInstanceIdentity) -> String {
        let object: [String: Any]
        switch identity {
        case .imageDescriptorDigest(let digest):
            object = ["id": id, "configuration": ["name": id, "descriptor": ["digest": digest]]]
        case .creationTime(let seconds, let nanos, _):
            let referenceDate = Double(seconds) + Double(nanos) / 1_000_000_000 - 978_307_200
            if section == .machines {
                object = ["id": id, "createdDate": referenceDate]
            } else {
                object = ["id": id, "configuration": ["name": id, "creationDate": referenceDate]]
            }
        }
        let data = try! JSONSerialization.data(withJSONObject: [object])
        return String(decoding: data, as: UTF8.self)
    }
}

private actor ResourceActionTestClient: ContainerClient {
    private let holdFirst: Bool
    private let holdList: Bool
    private var recorded: [[String]] = []
    private var failing: String?
    private var listResponses: [ContainerSection: String] = [:]
    private var scriptedLists: [ContainerSection: [String]] = [:]
    private var failingLists = Set<ContainerSection>()
    private var holdWasConsumed = false
    private var listHoldWasConsumed = false
    private var listStarted = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var listStartedWaiter: CheckedContinuation<Void, Never>?
    private var releaseListWaiter: CheckedContinuation<Void, Never>?

    init(holdFirst: Bool, holdList: Bool = false) { self.holdFirst = holdFirst; self.holdList = holdList }
    func requests() -> [[String]] { recorded.filter { !Self.isList($0) } }
    func allRequests() -> [[String]] { recorded }
    func listRequests() -> [[String]] { recorded.filter(Self.isList) }
    func setListResponse(_ response: String, section: ContainerSection) { listResponses[section] = response }
    func setListResponses(_ responses: [String], section: ContainerSection) { scriptedLists[section] = responses }
    func failList(section: ContainerSection) { failingLists.insert(section) }
    func reset(failing: String? = nil) { recorded = []; self.failing = failing; holdWasConsumed = false }
    func waitUntilStarted() async {
        if holdWasConsumed { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
    func waitUntilListStarted() async {
        if listStarted { return }
        await withCheckedContinuation { listStartedWaiter = $0 }
    }
    func releaseList() { releaseListWaiter?.resume(); releaseListWaiter = nil }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        recorded.append(request.arguments)
        if Self.isList(request.arguments) {
            let section = Self.section(for: request.arguments)
            if failingLists.contains(section) { throw TestResourceListError.failed }
            if holdList && !listHoldWasConsumed {
                listHoldWasConsumed = true
                listStarted = true
                listStartedWaiter?.resume()
                listStartedWaiter = nil
                await withCheckedContinuation { releaseListWaiter = $0 }
                try Task.checkCancellation()
            }
            let response: String
            if var queued = scriptedLists[section], !queued.isEmpty {
                response = queued.removeFirst()
                scriptedLists[section] = queued
            } else {
                response = listResponses[section] ?? Self.defaultList(section)
            }
            return CommandResult(standardOutput: response, standardError: "", exitCode: 0, terminationReason: .exit, duration: .zero)
        }
        if !holdWasConsumed {
            holdWasConsumed = true
            startedWaiter?.resume()
            startedWaiter = nil
            if holdFirst { await withCheckedContinuation { releaseWaiter = $0 } }
        }
        let failed = request.arguments.first == failing
        return CommandResult(standardOutput: "[]", standardError: failed ? "Command refused" : "", exitCode: failed ? 1 : 0, terminationReason: .exit, duration: .zero)
    }

    nonisolated func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    private static func isList(_ args: [String]) -> Bool {
        args.first == "list" || (args.count > 1 && ["image", "volume", "network", "machine", "registry"].contains(args[0]) && args[1] == "list")
    }

    private static func section(for args: [String]) -> ContainerSection {
        if args.first == "list" { return .containers }
        return switch args.first {
        case "image": .images
        case "volume": .volumes
        case "network": .networks
        case "machine": .machines
        default: .registries
        }
    }

    private static func defaultList(_ section: ContainerSection) -> String {
        let ids: [String]
        switch section {
        case .containers: ids = ["web", "first", "--all", " --force "]
        case .images: ids = ["--all", " --force ", "redis:7.2.4-alpine"]
        case .volumes, .networks, .machines: ids = [" --force "]
        default: ids = []
        }
        if section == .images {
            let digest = "sha256:\(String(repeating: "d", count: 64))"
            return "[" + ids.map { "{\"id\":\"\($0)\",\"configuration\":{\"name\":\"\($0)\",\"descriptor\":{\"digest\":\"\(digest)\"}}}" }.joined(separator: ",") + "]"
        }
        return "[" + ids.map { "{\"id\":\"\($0)\",\"configuration\":{\"name\":\"\($0)\",\"creationDate\":721692800},\"createdDate\":\"2023-11-14T22:13:20Z\"}" }.joined(separator: ",") + "]"
    }
}

private enum TestResourceListError: Error { case failed }
