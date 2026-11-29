import Foundation

/// Keep commands on the endpoint that supplied the inventory, even after 'docker context use'.
public enum DockerEndpoint: Hashable, Sendable {
    case context(String)
    case environmentHost

    public var label: String {
        switch self {
        case .context(let name): "Context · \(name)"
        case .environmentHost: "Host from DOCKER_HOST"
        }
    }

    /// Arguments that pin a Docker invocation to the selected context. Environment-host
    /// routing deliberately keeps using Docker's inherited host and TLS configuration.
    public var routingPrefix: [String] {
        switch self {
        case .context(let name): ["--context", name]
        case .environmentHost: []
        }
    }

    public func containerRequest(_ arguments: [String], captureLimit: Int = 128_000, timeout: Duration = .seconds(60)) -> CommandRequest {
        return CommandRequest(arguments: routingPrefix + ["container"] + arguments, captureLimit: captureLimit,
                              suppressOutputEvents: true, timeout: timeout)
    }

    public var listRequest: CommandRequest {
        // Ask for only the fields shown in the app. Commands and labels can contain credentials.
        let format = #"{"id":{{json .ID}},"name":{{json .Names}},"image":{{json .Image}},"state":{{json .State}},"status":{{json .Status}},"ports":{{json .Ports}},"networks":{{json .Networks}}}"#
        return containerRequest(["ls", "--all", "--no-trunc", "--format", format],
                                captureLimit: 8_000_000, timeout: .seconds(20))
    }
}

public struct DockerContainer: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let state: String
    public let status: String
    public let ports: String
    public let networks: String

    public static func decodeList(_ output: String) throws -> [Self] {
        let decoder = JSONDecoder()
        var ids = Set<String>()
        return try output.split(whereSeparator: \.isNewline).map { line in
            guard let item = try? decoder.decode(Self.self, from: Data(line.utf8)),
                  item.id.utf8.count == 64, item.id.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  ids.insert(item.id).inserted else {
                throw DockerContainerError("Docker returned an invalid container list. Refresh to try again.")
            }
            return item
        }
    }

    public var actions: [DockerContainerAction] {
        switch state {
        case "created", "exited": [.start, .remove]
        case "running": [.stop, .restart, .pause]
        case "paused": [.unpause]
        case "restarting": [.stop]
        case "dead": [.remove]
        default: []
        }
    }

    public func logsRequest(on endpoint: DockerEndpoint) -> CommandRequest {
        endpoint.containerRequest(["logs", "--tail", "200", "--timestamps", "--", id],
                                  captureLimit: 150_000, timeout: .seconds(20))
    }
}

public enum DockerContainerAction: String, Sendable {
    case start, stop, restart, pause, unpause, remove = "rm"

    public var title: String {
        switch self {
        case .unpause: "Resume"
        case .remove: "Remove"
        default: rawValue.capitalized
        }
    }

    public func request(for container: DockerContainer, on endpoint: DockerEndpoint) -> CommandRequest {
        endpoint.containerRequest([rawValue, "--", container.id])
    }
}

public struct DockerRunConfiguration: Sendable {
    public var image = ""
    public var name = ""
    public var publishedPorts = ""
    public var command = ""

    public init() {}

    public func request(on endpoint: DockerEndpoint) throws -> CommandRequest {
        let image = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty, !image.hasPrefix("-"), !image.contains(where: \.isWhitespace), !image.contains("\0") else {
            throw DockerContainerError("Enter a Docker image reference.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("\0"), !publishedPorts.contains("\0") else {
            throw DockerContainerError("Remove the null character from the launch settings.")
        }
        var arguments = ["run", "--detach"]
        if !name.isEmpty { arguments.append("--name=\(name)") }
        for port in publishedPorts.split(whereSeparator: \.isWhitespace) { arguments.append("--publish=\(port)") }
        arguments += ["--", image]
        arguments += try ContainerCommandTokenizer.tokenize(command)
        return endpoint.containerRequest(arguments, timeout: .seconds(600))
    }
}

public struct DockerContainerError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}
