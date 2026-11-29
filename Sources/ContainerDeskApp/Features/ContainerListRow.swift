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
