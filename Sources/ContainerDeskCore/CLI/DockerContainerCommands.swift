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

extension DockerEndpoint {
    /// One sample of CPU and memory for the given running containers. `--no-stream` makes Docker
    /// measure for about a second and exit, so callers poll this rather than holding a stream open.
    public func statsRequest(ids: [String]) -> CommandRequest {
        let format = #"{"id":{{json .ID}},"cpu":{{json .CPUPerc}},"memory":{{json .MemUsage}}}"#
        return containerRequest(["stats", "--no-stream", "--no-trunc", "--format", format, "--"] + ids,
                                captureLimit: 512_000, timeout: .seconds(20))
    }

    /// The CPU count Docker's engine can schedule on, used as the gauge's 100% for containers
    /// without their own CPU limit.
    public var engineCPUCountRequest: CommandRequest {
        CommandRequest(arguments: routingPrefix + ["info", "--format", "{{.NCPU}}"],
                       captureLimit: 1_024, suppressOutputEvents: true, timeout: .seconds(10))
    }
}

/// CPU and memory for one Docker container, as reported by `docker stats`.
public struct DockerContainerStats: Equatable, Sendable {
    public let id: String
    /// Percent of one CPU core, like the Apple runtime's raw figure; 200% means two cores busy.
    public let cpuPercent: Double?
    public let memoryUsageBytes: Int64?
    /// The container's memory limit, or the engine's total memory when no limit is set.
    public let memoryLimitBytes: Int64?

    public init(id: String, cpuPercent: Double?, memoryUsageBytes: Int64?, memoryLimitBytes: Int64?) {
        self.id = id
        self.cpuPercent = cpuPercent
        self.memoryUsageBytes = memoryUsageBytes
        self.memoryLimitBytes = memoryLimitBytes
    }

    private struct Line: Decodable { let id: String; let cpu: String; let memory: String }

    /// Lines that fail to parse are skipped so one odd container cannot blank every gauge.
    public static func decodeList(_ output: String) -> [String: Self] {
        let decoder = JSONDecoder()
        var result: [String: Self] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let item = try? decoder.decode(Line.self, from: Data(line.utf8)),
                  item.id.utf8.count == 64, item.id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
            let memory = item.memory.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            result[item.id] = Self(id: item.id, cpuPercent: percent(item.cpu),
                                   memoryUsageBytes: memory.first.flatMap(bytes),
                                   memoryLimitBytes: memory.count == 2 ? bytes(memory[1]) : nil)
        }
        return result
    }

    /// "12.34%" → 12.34. Docker prints "--" for containers it cannot sample.
    static func percent(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix("%"), let value = Double(trimmed.dropLast()), value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Docker's human sizes: "94.8MiB", "7.654GiB", "512kB", "0B".
    static func bytes(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let unitStart = trimmed.firstIndex(where: { $0.isLetter }),
              let number = Double(trimmed[..<unitStart]), number.isFinite, number >= 0 else { return nil }
        let multipliers: [String: Double] = [
            "B": 1,
            "kB": 1e3, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12,
            "KiB": 1_024, "MiB": 1_048_576, "GiB": 1_073_741_824, "TiB": 1_099_511_627_776,
        ]
        guard let multiplier = multipliers[String(trimmed[unitStart...])] else { return nil }
        let value = number * multiplier
        return value < Double(Int64.max) ? Int64(value.rounded()) : nil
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
