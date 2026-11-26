import ContainerDeskCore
import Foundation
import Testing
@testable import ContainerDeskApp

struct DockerContainersLiveTests {
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["CONTAINERDESK_DOCKER_TEST_IMAGE"]?.isEmpty == false))
    func manageDisposableContainerThroughTheDockerWorkspace() async throws {
        let app = AppStore()
        let store = app.dockerContainers
        await app.refreshContainerList(force: true)
        let inventory = try #require(store.inventory, "\(store.loadError ?? "Missing Docker inventory")")
        let endpoint = inventory.endpoint
        var form = DockerRunConfiguration()
        form.image = try #require(ProcessInfo.processInfo.environment["CONTAINERDESK_DOCKER_TEST_IMAGE"])
        form.name = "containerdesk-test-\(UUID().uuidString.lowercased())"
        form.command = #"sh -c 'echo containerdesk-log-check; exec sleep 120'"#
        do {
            let id = try await store.run(form, endpoint: endpoint, app: app)
            let item = try #require(store.inventory?.containers.first { $0.id == id && $0.name == form.name })
            #expect(item.state == "running")
            let logs = try await store.logs(for: item, endpoint: endpoint, app: app)
            #expect(logs.standardOutput.contains("containerdesk-log-check"))
            for (action, state): (DockerContainerAction, String) in [
                (.pause, "paused"), (.unpause, "running"), (.restart, "running"), (.stop, "exited"), (.start, "running"), (.stop, "exited")
            ] {
                try await store.perform(action, on: item, endpoint: endpoint, app: app)
                #expect(store.inventory?.containers.first { $0.id == id }?.state == state)
            }
            try await store.perform(.remove, on: item, endpoint: endpoint, app: app)
            let refreshed = try #require(store.inventory)
            #expect(!refreshed.containers.contains { $0.id == id })
        } catch {
            // A failed run can leave a created container. Target only this test's unique name on its original endpoint.
            let client = ProcessContainerClient(resolver: .init(cli: .docker))
            let cleanup = try await client.run(endpoint.containerRequest(["rm", "--force", "--", form.name]))
            if !cleanup.succeeded && !cleanup.standardError.contains("No such container") {
                Issue.record("Could not clean up \(form.name) on \(endpoint.label)")
            }
            throw error
        }
    }
}
