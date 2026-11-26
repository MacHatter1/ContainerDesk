import ContainerDeskCore
import Foundation
import Observation

struct DockerInventory: Equatable, Sendable {
    let endpoint: DockerEndpoint
    let containers: [DockerContainer]

    @concurrent static func load(using client: any ContainerClient, usesEnvironmentHost: Bool) async throws -> Self {
        func read(_ request: CommandRequest) async throws -> String {
            let result = try await client.run(request)
            guard result.succeeded else { throw CommandFailure(result: result, request: request) }
            guard !result.outputTruncated else { throw DockerContainerError("Docker’s response exceeded the output limit.") }
            return result.standardOutput
        }

        let endpoint: DockerEndpoint
        if usesEnvironmentHost {
            endpoint = .environmentHost
        } else {
            let request = CommandRequest(arguments: ["context", "show"], captureLimit: 8_192,
                                         suppressOutputEvents: true, timeout: .seconds(10))
            let name = try await read(request).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), !name.contains("\0") else {
                throw DockerContainerError("Docker did not return a context name.")
            }
            endpoint = .context(name)
        }
        try Task.checkCancellation()
        let output = try await read(endpoint.listRequest)
        return try Self(endpoint: endpoint, containers: DockerContainer.decodeList(output))
    }
}

@MainActor @Observable
final class DockerContainersStore {
    private(set) var inventory: DockerInventory?
    private(set) var loadError: String?
    private(set) var isRefreshing = false
    private(set) var operationTitle: String?
    private let client: any ContainerClient
    private let usesEnvironmentHost: Bool
    private var generation = 0
    private var lastAttempt: Date?

    init(client: any ContainerClient, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.client = client
        usesEnvironmentHost = !(environment["DOCKER_HOST"] ?? "").isEmpty && (environment["DOCKER_CONTEXT"] ?? "").isEmpty
    }

    func refresh(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !force, isRefreshing || lastAttempt.map({ Date.now.timeIntervalSince($0) < 12 }) == true { return }
        generation += 1
        let current = generation
        isRefreshing = true
        defer { if current == generation { isRefreshing = false } }
        do {
            let next = try await DockerInventory.load(using: client, usesEnvironmentHost: usesEnvironmentHost)
            guard !Task.isCancelled, generation == current else { return }
            if inventory != next { inventory = next }
            loadError = nil
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            inventory = nil
            loadError = error.localizedDescription
        }
        lastAttempt = .now
    }

    func perform(_ action: DockerContainerAction, on container: DockerContainer, endpoint: DockerEndpoint, app: AppStore) async throws {
        guard let latest = inventory?.containers.first(where: { $0.id == container.id }), latest.actions.contains(action) else {
            throw DockerContainerError("The container changed. Review its current state and try again.")
        }
        _ = try await mutate(action.request(for: container, on: endpoint), endpoint: endpoint,
                             title: "\(action.title) Docker container \(container.name)", app: app)
    }

    func run(_ configuration: DockerRunConfiguration, endpoint: DockerEndpoint, app: AppStore) async throws -> String {
        let request = try configuration.request(on: endpoint)
        let result = try await mutate(request, endpoint: endpoint, title: "Run Docker container", app: app)
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func mutate(_ request: CommandRequest, endpoint: DockerEndpoint, title: String, app: AppStore) async throws -> CommandResult {
        guard inventory?.endpoint == endpoint else { throw RuntimeOperationError.runtimeChanged }
        guard operationTitle == nil else { throw DockerContainerError("Another Docker container action is in progress.") }
        operationTitle = title
        defer { operationTitle = nil }
        let result: CommandResult
        do {
            result = try await app.executeDocker(request, title: title, using: client)
        } catch {
            // A timeout or a daemon error can arrive after the container has changed.
            if !app.isShuttingDown { await refresh(force: true) }
            throw error
        }
        if !app.isShuttingDown { await refresh(force: true) }
        return result
    }

    func logs(for container: DockerContainer, endpoint: DockerEndpoint, app: AppStore) async throws -> CommandResult {
        let request = container.logsRequest(on: endpoint)
        return try await app.executeDocker(request, title: "Read Docker logs for \(container.name)", using: client)
    }
}
