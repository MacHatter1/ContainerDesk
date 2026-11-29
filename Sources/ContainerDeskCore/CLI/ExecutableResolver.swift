import Foundation

public enum ContainerCLI: String, Sendable {
    case apple = "container"
    case docker
}

public struct ExecutableResolver: Sendable {
    public var overridePath: String?
    public let cli: ContainerCLI

    public init(overridePath: String? = nil, cli: ContainerCLI = .apple) {
        self.overridePath = overridePath
        self.cli = cli
    }

    public func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let overridePath, !overridePath.isEmpty {
            var isDirectory: ObjCBool = false
            guard overridePath.hasPrefix("/"), FileManager.default.fileExists(atPath: overridePath, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: overridePath) else { return nil }
            return URL(fileURLWithPath: overridePath)
        }

        let pathDirectories = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
            .filter { $0.hasPrefix("/") }.map(String.init)
        let homebrew = ["/opt/homebrew/bin", "/usr/local/bin"]
        let directories: [String]
        switch cli {
        case .apple:
            directories = homebrew + pathDirectories
        case .docker:
            let home = FileManager.default.homeDirectoryForCurrentUser
            directories = pathDirectories + homebrew + [
                home.appendingPathComponent(".docker/bin").path,
                "/Applications/Docker.app/Contents/Resources/bin"
            ]
        }
        for directory in directories {
            let path = URL(fileURLWithPath: directory).appendingPathComponent(cli.rawValue).path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: path) else { continue }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Preserves the GUI caller's environment (HOME, SSH_AUTH_SOCK, proxy settings, etc.) and adds Homebrew to PATH.
    public static func normalizedEnvironment(
        inherited: [String: String] = ProcessInfo.processInfo.environment,
        additional: [String: String] = [:]
    ) -> [String: String] {
        var environment = inherited
        let currentPath = inherited["PATH"] ?? ""
        var paths = ["/opt/homebrew/bin", "/usr/local/bin"] + currentPath.split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
        var seen = Set<String>()
        paths = paths.filter { seen.insert($0).inserted }
        environment["PATH"] = paths.joined(separator: ":")
        environment.merge(additional) { _, new in new }
        return environment
    }
}
