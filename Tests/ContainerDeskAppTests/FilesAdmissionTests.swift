import AppKit
import ApplicationServices
import ContainerDeskCore
import Observation
import ObjectiveC
import SwiftUI
import Testing
@testable import ContainerDeskApp

@Suite(.serialized)
struct FilesAdmissionTests {
    @MainActor @Test func openingAndReenteringFilesDoesNotRunACommand() async throws {
        _ = NativeTestApplication.shared
        let client = FilesAdmissionClient(output: "root listing")
        let fixture = try FilesAdmissionFixture(client: client)
        defer { fixture.tearDown() }

        try await waitUntil(fixture.host) { button("List Root Files", in: fixture.host) != nil }
        // Let view appearance tasks settle after the explicit Files entry point appears.
        try await Task.sleep(for: .milliseconds(120))
        fixture.host.layoutSubtreeIfNeeded()
        #expect(await client.requestCount == 0)
        #expect(button("Refresh details", in: fixture.host) == nil)

        fixture.selection.tab = .overview
        fixture.host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        fixture.selection.tab = .files
        try await waitUntil(fixture.host) { button("List Root Files", in: fixture.host) != nil }
        try await Task.sleep(for: .milliseconds(120))
        fixture.host.layoutSubtreeIfNeeded()

        #expect(await client.requestCount == 0)
        #expect(fixture.store.operations.isEmpty)
        #expect(button("Refresh details", in: fixture.host) == nil)
    }

    @MainActor @Test func overviewRefreshReadsInventoryAndStatsOmitsTheInactiveControl() async throws {
        _ = NativeTestApplication.shared
        let client = FilesAdmissionClient(output: "[]")
        let fixture = try FilesAdmissionFixture(client: client)
        defer { fixture.tearDown() }
        fixture.selection.tab = .overview
        try await waitUntil(fixture.host) { button("Refresh details", in: fixture.host) != nil }
        let refresh = try #require(button("Refresh details", in: fixture.host))
        #expect(press(refresh))
        try await waitUntil(fixture.host) { fixture.store.snapshots[.containers]?.state == .loaded }
        #expect(await client.requests.contains(["list", "--all", "--format", "json"]))
        fixture.selection.tab = .stats
        try await waitUntil(fixture.host) { button("Refresh details", in: fixture.host) == nil }
    }

    @MainActor @Test func logsSnapshotAndFollowPublishOnlyMaskedText() async throws {
        _ = NativeTestApplication.shared
        let client = FilesAdmissionClient(output: "TOKEN=snapshot-fixture\nready")
        let fixture = try FilesAdmissionFixture(client: client)
        defer { fixture.tearDown() }
        fixture.selection.tab = .logs
        try await waitUntil(fixture.host) { fixture.selection.output == "TOKEN=••••\nready" }
        fixture.detailState.followLogs = true
        try await waitUntil(fixture.host) { fixture.selection.output == "healthy\nAPI_TOKEN=••••\n" }
    }

    @MainActor @Test func explicitListingUsesTrackedAdmissionAndDisplaysItsOutput() async throws {
        _ = NativeTestApplication.shared
        let output = "drwxr-xr-x  root listing fixture"
        let client = FilesAdmissionClient(output: output)
        let fixture = try FilesAdmissionFixture(client: client)
        defer { fixture.tearDown() }
        try await waitUntil(fixture.host) { button("List Root Files", in: fixture.host) != nil }
        try await Task.sleep(for: .milliseconds(100))

        let limitsToken = try #require(fixture.store.runtimeOperations.beginLimitsChange("other-container"))
        defer { fixture.store.runtimeOperations.endLimitsChange(limitsToken) }
        let listButton = try #require(button("List Root Files", in: fixture.host))
        #expect(press(listButton))
        try await waitUntil(fixture.host) { fixture.detailState.error != nil }
        #expect(fixture.detailState.error == "Wait for the container limits change to finish before changing runtime resources.")
        #expect(await client.requestCount == 0)
        #expect(fixture.store.operations.isEmpty)

        fixture.store.runtimeOperations.endLimitsChange(limitsToken)
        let retryButton = try #require(button("List Root Files", in: fixture.host))
        #expect(press(retryButton))
        try await waitUntil(fixture.host) { fixture.detailState.fileOutput == output && !fixture.detailState.fileOperationRunning }

        #expect(await client.requestCount == 1)
        #expect(await client.requests == [["exec", "fixture", "ls", "-la", "/"]])
        #expect(fixture.detailState.fileOutput == output)
        #expect(fixture.store.operations.count == 1)
        #expect(fixture.store.operations.first?.title == "List Container Files")
        #expect(fixture.store.operations.first?.state == .succeeded)
    }

    @MainActor @Test func emptyDockerOnlyInventoryOffersRunOnTheReviewedEngine() async throws {
        _ = NativeTestApplication.shared
        let docker = DockerFixture()
        await docker.setListResponse(.empty)
        let suite = "DockerEmptyState.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/missing/apple-container", forKey: "containerDesk.cliPath")
        let app = AppStore(defaults: defaults, dockerClient: docker)
        await app.refreshContainerList()
        let inventory = try #require(app.dockerContainers.inventory)
        #expect(inventory.containers.isEmpty)
        let state = ResourceFeatureState()
        let host = NSHostingView(rootView: ResourceFeatureView(section: .containers, store: app, sceneID: suite,
            activation: ResourceFeatureActivation(isActive: false), state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 720), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await waitUntil(host) { button("Run Docker Container…", in: host) != nil }
        let run = try #require(button("Run Docker Container…", in: host))
        #expect(press(run))
        guard case .run(let target) = state.dockerSheet else {
            Issue.record("Expected the empty state's Run button to open the Docker run sheet.")
            return
        }
        #expect(target == inventory.connection && !state.showingCreate)
        #expect(await docker.workloadCalls.isEmpty)
    }

    @MainActor private func waitUntil(_ host: NSView, condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @MainActor private func button(_ name: String, in view: NSView) -> NSObject? {
        buttons(in: view).first { label($0) == name }
    }

    @MainActor private func buttons(in value: Any) -> [NSObject] {
        guard let object = value as? NSObject else { return [] }
        let roleSelector = NSSelectorFromString("accessibilityRole")
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        var result: [NSObject] = []
        if object.responds(to: roleSelector),
           object.perform(roleSelector)?.takeUnretainedValue() as? String == NSAccessibility.Role.button.rawValue {
            result.append(object)
        }
        if object.responds(to: childrenSelector),
           let children = object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
            for child in children { result += buttons(in: child) }
        }
        return result
    }

    @MainActor private func label(_ object: NSObject) -> String? {
        for name in ["accessibilityLabel", "accessibilityTitle"] {
            let selector = NSSelectorFromString(name)
            if object.responds(to: selector), let value = object.perform(selector)?.takeUnretainedValue() as? String {
                return value
            }
        }
        return nil
    }

    @MainActor private func press(_ object: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard let method = class_getInstanceMethod(type(of: object), selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(method_getImplementation(method), to: Press.self)(object, selector).boolValue
    }
}

@MainActor
private final class FilesAdmissionFixture {
    let store: AppStore
    let detailState = ResourceDetailState()
    let selection = FilesAdmissionTabSelection()
    let host: NSHostingView<FilesAdmissionRoot>
    private let window: NSWindow
    private let defaults: UserDefaults
    private let defaultsSuite: String

    init(client: any ContainerClient) throws {
        defaultsSuite = "FilesAdmission.\(UUID())"
        defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defaults.set("/fixture/container", forKey: "containerDesk.cliPath")
        store = AppStore(client: client, defaults: defaults)
        let activation = ResourceFeatureActivation(isActive: true)
        host = NSHostingView(rootView: FilesAdmissionRoot(
            selection: selection,
            resource: .init(id: "fixture", title: "Fixture", state: "running"),
            store: store,
            detailState: detailState,
            activation: activation
        ))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
    }

    func tearDown() {
        window.contentView = nil
        window.close()
        defaults.removePersistentDomain(forName: defaultsSuite)
    }
}

@MainActor @Observable
private final class FilesAdmissionTabSelection {
    var tab: ResourceDetailTab = .files
    var output = ""
}

@MainActor
private struct FilesAdmissionRoot: View {
    @Bindable var selection: FilesAdmissionTabSelection
    let resource: ResourceSummary
    let store: AppStore
    let detailState: ResourceDetailState
    let activation: ResourceFeatureActivation

    var body: some View {
        ResourceDetailPane(
            resource: resource,
            section: .containers,
            tab: $selection.tab,
            transientText: $selection.output,
            store: store,
            limitsOperationInProgress: false,
            activation: activation,
            detailState: detailState,
            currentResourceID: { resource.id },
            onNotice: { _ in },
            action: { _ in },
            onRun: { _ in },
            onEditLimits: {}
        )
    }
}

private actor FilesAdmissionClient: ContainerClient {
    private(set) var requests: [[String]] = []
    private let output: String

    init(output: String) { self.output = output }
    var requestCount: Int { requests.count }

    func run(_ request: CommandRequest) async throws -> CommandResult {
        requests.append(request.arguments)
        return .init(standardOutput: output, standardError: "", exitCode: 0, terminationReason: .exit, duration: .zero)
    }

    nonisolated func stream(_ request: CommandRequest) -> AsyncThrowingStream<CommandEvent, Error> {
        AsyncThrowingStream {
            $0.yield(.standardOutput("healthy\nAPI_TO"))
            $0.yield(.standardOutput("KEN=follow-fixture"))
            $0.yield(.completed(.init(standardOutput: "", standardError: "", exitCode: 0, terminationReason: .exit, duration: .zero)))
            $0.finish()
        }
    }
}
