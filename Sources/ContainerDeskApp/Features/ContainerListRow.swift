import ContainerDeskCore
import Foundation

/// IDs are for the table's selection only. Commands always use the original runtime ID.
struct ContainerListRow: Identifiable {
    let summary: ResourceSummary
    let docker: DockerContainerTarget?

    static func appleID(_ rawID: String) -> String { "apple/" + rawID }
    var id: String { docker?.id ?? Self.appleID(summary.id) }

    init(apple: ResourceSummary) {
        summary = apple
        docker = nil
    }

    init(docker target: DockerContainerTarget) {
        docker = target
        let item = target.container
        summary = ResourceSummary(id: item.id, title: item.name, state: item.state,
                                  details: ResourceDetails(imageReference: item.image))
    }

    static func rows(apple: [ResourceSummary], docker: DockerInventory?) -> [Self] {
        var rows = apple.map(Self.init(apple:))
        if let docker {
            rows += docker.containers.map { Self(docker: DockerContainerTarget(container: $0, connection: docker.connection)) }
        }
        return rows
    }

    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        let fields = [summary.title, summary.id, summary.state, summary.subtitle, summary.details.imageReference,
                      docker == nil ? "Apple" : "Docker", docker?.container.ports]
        return fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }
}

struct DockerContainerTarget: Identifiable {
    let container: DockerContainer
    let connection: DockerEngineConnection
    var id: String { Self.listID(container.id, on: connection) }

    static func listID(_ rawID: String, on connection: DockerEngineConnection) -> String { connection.listID(for: rawID) }
}

/// Compact, consistent table text for Apple and Docker container rows.
enum ContainerListFormat {
    /// `docker.io/library/mysql:8.4` → `mysql:8.4`; `wdw@sha256:…` → `wdw@7dcddc01f1ab`;
    /// a bare `sha256:…` image ID → `sha256:e7abadc479c9`.
    static func image(_ reference: String) -> String {
        if reference.hasPrefix("sha256:") { return "sha256:" + reference.dropFirst(7).prefix(12) }
        let leaf = reference.split(separator: "/").last.map(String.init) ?? reference
        guard let at = leaf.range(of: "@sha256:") else { return leaf }
        return String(leaf[..<at.lowerBound]) + "@" + leaf[at.upperBound...].prefix(12)
    }

    /// Docker's `0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 3306/tcp` → `8080→80, 3306/tcp`,
    /// matching the Apple rows. Loopback or specific host addresses are kept.
    static func dockerPorts(_ raw: String) -> String {
        var seen = Set<String>()
        return raw.split(separator: ",").compactMap { part -> String? in
            let entry = part.trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty else { return nil }
            let value: String
            if let arrow = entry.range(of: "->") {
                var host = String(entry[..<arrow.lowerBound])
                for wildcard in ["0.0.0.0:", "[::]:", ":::"] where host.hasPrefix(wildcard) {
                    host = String(host.dropFirst(wildcard.count))
                }
                var container = String(entry[arrow.upperBound...])
                if container.hasSuffix("/tcp") { container = String(container.dropLast(4)) }
                value = "\(host)→\(container)"
            } else {
                value = entry
            }
            return seen.insert(value).inserted ? value : nil
        }.joined(separator: ", ")
    }
}

struct DockerCPUDisplay {
    let value: String
    let description: String
    let engineFraction: Double?

    init(percent: Double, engineCPUs: Int?) {
        let oneCore = String(format: "%.1f%%", percent)
        if let cores = engineCPUs, cores > 0 {
            let share = percent / Double(cores)
            let formatted = String(format: "%.1f%%", share)
            value = "\(formatted) engine"
            description = "\(formatted) of Docker engine capacity (\(cores) CPUs), \(oneCore) of one core"
            engineFraction = min(max(share / 100, 0), 1)
        } else {
            value = "\(oneCore) 1-core"
            description = "\(oneCore) of one CPU core"
            engineFraction = nil
        }
    }
}
