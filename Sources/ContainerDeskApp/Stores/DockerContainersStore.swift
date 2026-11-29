import ContainerDeskCore
import CryptoKit
import Foundation
import Observation

/// A private identity for the routing fields and daemon observed on one Docker route.
/// The identity is only exposed through row IDs; its inputs never enter UI text or Activity.
struct DockerEngineConnection: Equatable, Sendable {
    let endpoint: DockerEndpoint
    private let fingerprint: String

    fileprivate init(endpoint: DockerEndpoint, host: String, tls: String, daemonID: String) {
        var material = Data()
        for field in [endpoint.label, host, tls, daemonID] {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { material.append(contentsOf: $0) }
            material.append(contentsOf: field.utf8)
        }
        fingerprint = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        self.endpoint = endpoint
    }

    func listID(for fullContainerID: String) -> String { "docker/\(fingerprint)/\(fullContainerID)" }

    fileprivate static func observe(using client: any ContainerClient, endpoint: DockerEndpoint,
                                    environmentHost: String, tlsEnabled: Bool, tlsVerify: Bool) async throws -> Self {
        let host: String
        let tls: String
        if case .context(let name) = endpoint {
            let format = #"{{json (index .Endpoints "docker")}}"#
            let request = CommandRequest(arguments: endpoint.routingPrefix + ["context", "inspect", "--format", format, "--", name],
                                          captureLimit: 16_384, suppressOutputEvents: true, timeout: .seconds(10))
            let output = try await probeOutput(request, using: client, failure: "Docker could not inspect the selected context.")
            guard let data = output.data(using: .utf8),
                  let inspected = try? JSONDecoder().decode(DockerContextEndpoint.self, from: data),
                  Self.isValidRouteHost(inspected.host) else {
                throw DockerContainerError("Docker returned incomplete connection details for the selected context.")
            }
            host = inspected.host
            tls = "skipVerify=\(inspected.skipTLSVerify)"
        } else {
            guard Self.isValidRouteHost(environmentHost) else {
                throw DockerContainerError("Docker’s selected host is unavailable or malformed, so the engine cannot be verified.")
            }
            host = environmentHost
            tls = "enabled=\(tlsEnabled),verify=\(tlsVerify)"
        }

        let request = CommandRequest(arguments: endpoint.routingPrefix + ["info", "--format", "{{.ID}}"],
                                     captureLimit: 4_096, suppressOutputEvents: true, timeout: .seconds(10))
        let daemonID = try await probeOutput(request, using: client, failure: "Docker could not verify the selected engine.")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !daemonID.isEmpty, daemonID.utf8.count <= 256,
              daemonID.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f && !$0.properties.isWhitespace }) else {
            throw DockerContainerError("Docker returned an invalid engine identity. Refresh Docker and try again.")
        }
        return Self(endpoint: endpoint, host: host, tls: tls, daemonID: daemonID)
    }

    private static func isValidRouteHost(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 8_192 &&
        !host.contains(where: \.isWhitespace) &&
        host.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }
}

private struct DockerContextEndpoint: Decodable {
    let host: String
    let skipTLSVerify: Bool
    enum CodingKeys: String, CodingKey {
        case host = "Host"
        case skipTLSVerify = "SkipTLSVerify"
    }
}

private func probeOutput(_ request: CommandRequest, using client: any ContainerClient, failure: String) async throws -> String {
    let result: CommandResult
    do {
        result = try await client.run(request)
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        throw DockerContainerError(failure)
    }
    guard result.succeeded, !result.outputTruncated else { throw DockerContainerError(failure) }
    return result.standardOutput
}

struct DockerInventory: Equatable, Sendable {
    let connection: DockerEngineConnection
    let containers: [DockerContainer]

    @concurrent static func load(using client: any ContainerClient, usesEnvironmentHost: Bool,
                                 environmentHost: String, tlsEnabled: Bool, tlsVerify: Bool) async throws -> Self {
        let endpoint: DockerEndpoint
        if usesEnvironmentHost {
            endpoint = .environmentHost
        } else {
            let request = CommandRequest(arguments: ["context", "show"], captureLimit: 8_192,
                                         suppressOutputEvents: true, timeout: .seconds(10))
            let name = try await probeOutput(request, using: client, failure: "Docker could not identify its selected context.")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), !name.contains("\0") else {
                throw DockerContainerError("Docker did not return a context name.")
            }
            endpoint = .context(name)
        }
        try Task.checkCancellation()
        let before = try await DockerEngineConnection.observe(using: client, endpoint: endpoint,
                                                               environmentHost: environmentHost, tlsEnabled: tlsEnabled,
                                                               tlsVerify: tlsVerify)
        let list = try await probeOutput(endpoint.listRequest, using: client, failure: "Docker could not load containers from the selected engine.")
        try Task.checkCancellation()
        let after = try await DockerEngineConnection.observe(using: client, endpoint: endpoint,
                                                              environmentHost: environmentHost, tlsEnabled: tlsEnabled,
                                                              tlsVerify: tlsVerify)
        guard before == after else {
            throw DockerContainerError("The Docker connection changed while containers were loading. Refresh Docker and review the current engine.")
        }
        return Self(connection: before, containers: try DockerContainer.decodeList(list))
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
    private let environmentHost: String
    private let tlsEnabled: Bool
    private let tlsVerify: Bool
    private var generation = 0
    private var lastAttempt: Date?

    init(client: any ContainerClient, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.client = client
        let host = environment["DOCKER_HOST"] ?? ""
        let context = environment["DOCKER_CONTEXT"] ?? ""
        usesEnvironmentHost = !host.isEmpty && context.isEmpty
        environmentHost = host
        tlsVerify = !(environment["DOCKER_TLS_VERIFY"] ?? "").isEmpty
        tlsEnabled = tlsVerify || !(environment["DOCKER_TLS"] ?? "").isEmpty
    }

    func refresh(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !force, isRefreshing || lastAttempt.map({ Date.now.timeIntervalSince($0) < 12 }) == true { return }
        generation += 1
        let current = generation
        isRefreshing = true
        defer { if current == generation { isRefreshing = false } }
        do {
            let next = try await DockerInventory.load(using: client, usesEnvironmentHost: usesEnvironmentHost,
                                                      environmentHost: environmentHost, tlsEnabled: tlsEnabled,
                                                      tlsVerify: tlsVerify)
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

    func perform(_ action: DockerContainerAction, on container: DockerContainer,
                 connection: DockerEngineConnection, app: AppStore) async throws {
        guard inventory?.connection == connection,
              let latest = inventory?.containers.first(where: { $0.id == container.id }), latest.actions.contains(action) else {
            throw RuntimeOperationError.runtimeChanged
        }
        try await mutate(action.request(for: container, on: connection.endpoint), connection: connection,
                         title: "\(action.title) Docker container \(container.name)", app: app) {
            guard let current = self.inventory, current.connection == connection,
                  let latest = current.containers.first(where: { $0.id == container.id }), latest.actions.contains(action) else {
                throw RuntimeOperationError.runtimeChanged
            }
        }
    }

    func run(_ configuration: DockerRunConfiguration, connection: DockerEngineConnection, app: AppStore) async throws -> String {
        let request = try configuration.request(on: connection.endpoint)
        let result = try await mutate(request, connection: connection, title: "Run Docker container", app: app)
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func mutate(_ request: CommandRequest, connection: DockerEngineConnection, title: String, app: AppStore,
                        revalidate: () throws -> Void = {}) async throws -> CommandResult {
        guard inventory?.connection == connection else { throw RuntimeOperationError.runtimeChanged }
        guard operationTitle == nil else { throw DockerContainerError("Another Docker container action is in progress.") }
        operationTitle = title
        defer { operationTitle = nil }
        try Task.checkCancellation()
        guard !app.isShuttingDown else { throw RuntimeOperationError.shuttingDown }
        try await verifyConnection(connection)
        try Task.checkCancellation()
        guard !app.isShuttingDown else { throw RuntimeOperationError.shuttingDown }
        guard inventory?.connection == connection else { throw RuntimeOperationError.runtimeChanged }
        try revalidate()
        let result: CommandResult
        do {
            result = try await app.executeDocker(request, title: title, using: client)
        } catch {
            if !app.isShuttingDown { await refresh(force: true) }
            throw error
        }
        if !app.isShuttingDown { await refresh(force: true) }
        return result
    }

    func logs(for container: DockerContainer, connection: DockerEngineConnection, app: AppStore) async throws -> CommandResult {
        try Task.checkCancellation()
        guard !app.isShuttingDown else { throw RuntimeOperationError.shuttingDown }
        try await verifyConnection(connection)
        try Task.checkCancellation()
        guard !app.isShuttingDown else { throw RuntimeOperationError.shuttingDown }
        let request = container.logsRequest(on: connection.endpoint)
        return try await app.executeDocker(request, title: "Read Docker logs for \(container.name)", using: client)
    }

    func verifyConnection(_ connection: DockerEngineConnection) async throws {
        let observed: DockerEngineConnection
        do {
            observed = try await DockerEngineConnection.observe(using: client, endpoint: connection.endpoint,
                                                                environmentHost: environmentHost, tlsEnabled: tlsEnabled,
                                                                tlsVerify: tlsVerify)
        } catch {
            if error is CancellationError { throw error }
            throw DockerContainerError("The reviewed Docker connection could not be verified. Refresh Docker and review the action again.")
        }
        guard observed == connection else {
            throw DockerContainerError("The Docker connection changed since this action was reviewed. Refresh Docker and review it again.")
        }
    }
}
