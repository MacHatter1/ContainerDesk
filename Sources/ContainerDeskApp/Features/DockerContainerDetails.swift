import ContainerDeskCore
import SwiftUI

struct DockerConnectionStatus: View {
    let store: DockerContainersStore
    @State private var showingStatus = false

    var body: some View {
        Button {
            showingStatus.toggle()
        } label: {
            let title = store.inventory != nil ? "Docker connected" : (store.loadError == nil ? "Checking Docker" : "Docker unavailable")
            Label(title, systemImage: "shippingbox.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .popover(isPresented: $showingStatus) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Docker Engine").font(.headline)
                Text(store.inventory?.connection.endpoint.label ?? store.loadError ?? "Connecting…").textSelection(.enabled)
                Button("Refresh Docker") { Task { await store.refresh(force: true) } }
                    .disabled(store.isRefreshing)
            }.padding().frame(idealWidth: 330)
        }
    }
}

/// Laid out like the Apple container details: an identity header with actions, then a
/// grouped list, so the two engines read the same in one table.
struct DockerContainerDetails: View {
    let target: DockerContainerTarget
    let app: AppStore
    let state: ResourceFeatureState

    private var container: DockerContainer { target.container }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form {
                Section {
                    LabeledContent("Status", value: container.status.isEmpty ? "—" : container.status)
                    LabeledContent("Image", value: container.image)
                    LabeledContent("Ports", value: ports)
                    LabeledContent("Networks", value: container.networks.isEmpty ? "—" : container.networks)
                }
                if container.state == "running" {
                    Section("Usage") {
                        LabeledContent("CPU", value: cpuText)
                        LabeledContent("Memory", value: memoryText)
                    }
                }
                Section("Identity") {
                    LabeledContent("ID") {
                        Text(container.id).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
                    }
                    LabeledContent("Engine", value: target.connection.endpoint.label)
                }
            }
            .formStyle(.grouped)
            .textSelection(.enabled)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: ContainerSection.containers.symbol).font(.title2).foregroundStyle(.tint)
                .frame(width: 36, height: 36).background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(container.name).font(.headline).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    StateBadge(state: container.state).fixedSize()
                    Spacer(minLength: 0)
                }
                Text("Docker · \(target.connection.endpoint.label)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
            HStack(spacing: 8) { DockerContainerButtons(target: target, app: app, state: state) }
                .buttonStyle(.bordered)
                .fixedSize()
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var ports: String {
        let formatted = ContainerListFormat.dockerPorts(container.ports)
        return formatted.isEmpty ? "None published" : formatted
    }

    private var sample: DockerContainerStats? { app.dockerContainers.stats[container.id] }

    private var cpuText: String {
        guard let percent = sample?.cpuPercent else { return "Measuring…" }
        return DockerCPUDisplay(percent: percent, engineCPUs: app.dockerContainers.engineCPUCount).description
    }

    private var memoryText: String {
        guard let usage = sample?.memoryUsageBytes else { return "Measuring…" }
        guard let limit = sample?.memoryLimitBytes, limit > 0 else { return memorySizeLabel(usage) }
        let percent = Int((Double(usage) / Double(limit) * 100).rounded())
        return "\(memorySizeLabel(usage)) of \(memorySizeLabel(limit)) (\(percent)%)"
    }
}

struct DockerContainerButtons: View {
    let target: DockerContainerTarget
    let app: AppStore
    let state: ResourceFeatureState

    var body: some View {
        ForEach(target.container.actions, id: \.self) { action in
            Button("\(action.title)…", role: action == .remove ? .destructive : nil) {
                state.dockerReview = DockerActionReview(action: action, target: target)
            }.disabled(app.dockerContainers.operationTitle != nil)
        }
        Button("View Logs", systemImage: "text.alignleft") { state.dockerSheet = .logs(target) }
    }
}

struct DockerActionReview {
    let action: DockerContainerAction
    let target: DockerContainerTarget
    var message: String {
        let command = action.request(for: target.container, on: target.connection.endpoint).preview(for: .docker)
        let consequence = action == .remove ? "This deletes the container and its writable layer.\n\n" : ""
        return "\(consequence)\(target.connection.endpoint.label)\n\(command)"
    }
}

enum DockerSheet: Identifiable {
    case run(DockerEngineConnection), logs(DockerContainerTarget)
    var id: String {
        switch self {
        case .run: "run"
        case .logs(let target): target.id
        }
    }
}

struct DockerContainerPresentations: ViewModifier {
    let app: AppStore
    @Bindable var state: ResourceFeatureState

    func body(content: Content) -> some View {
        content
            .confirmationDialog(state.dockerReview.map { "\($0.action.title) “\($0.target.container.name)”?" } ?? "Confirm Docker Action",
                                isPresented: Binding(get: { state.dockerReview != nil }, set: { if !$0 { state.dockerReview = nil } }),
                                titleVisibility: .visible, presenting: state.dockerReview) { review in
                Button(review.action.title, role: review.action == .remove ? .destructive : nil) {
                    Task {
                        state.dockerError = nil
                        do {
                            try await app.dockerContainers.perform(review.action, on: review.target.container,
                                                                   connection: review.target.connection, app: app)
                        } catch { state.dockerError = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .sheet(item: $state.dockerSheet) { sheet in
                switch sheet {
                case .run(let connection):
                    DockerRunSheet(app: app, connection: connection) { id in
                        guard app.dockerContainers.inventory?.connection == connection else { return }
                        state.query = ""
                        let key = DockerContainerTarget.listID(id, on: connection)
                        state.selection = [key]
                        state.focusedID = key
                    }
                case .logs(let target):
                    DockerLogsSheet(app: app, container: target.container, connection: target.connection)
                }
            }
    }
}

struct DockerRunSheet: View {
    let app: AppStore
    let connection: DockerEngineConnection
    let onRun: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var form = DockerRunConfiguration()
    @State private var launch: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Run Docker Container").font(ContainerDeskTypography.title)
            Text(connection.endpoint.label).foregroundStyle(.secondary)
            Form {
                TextField("Image", text: $form.image, prompt: Text("nginx:alpine"))
                TextField("Name", text: $form.name, prompt: Text("Assigned by Docker"))
                TextField("Published ports", text: $form.publishedPorts, prompt: Text("127.0.0.1:8080:80"))
                    .help("Separate multiple port mappings with spaces.")
                TextField("Command", text: $form.command, prompt: Text("Image default"))
            }.disabled(launch != nil)
            Text("Docker pulls the image if it is missing from this engine.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { InlineNotice(message: error, kind: .error) }
            HStack {
                if launch != nil { ProgressView("Starting container…").controlSize(.small) }
                Spacer()
                Button("Cancel") { launch?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Run") {
                    error = nil
                    launch = Task {
                        defer { launch = nil }
                        do {
                            let id = try await app.dockerContainers.run(form, connection: connection, app: app)
                            try Task.checkCancellation()
                            onRun(id)
                            dismiss()
                        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(launch != nil || form.image.trimmedFormValue.isEmpty || app.dockerContainers.operationTitle != nil)
            }
        }.padding(22).frame(width: 480).interactiveDismissDisabled(launch != nil)
    }
}

private struct DockerLogsSheet: View {
    let app: AppStore
    let container: DockerContainer
    let connection: DockerEngineConnection
    @Environment(\.dismiss) private var dismiss
    @State private var output: String?
    @State private var error: String?
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(container.name).font(ContainerDeskTypography.title)
                    Text("\(connection.endpoint.label) · Last 200 log lines").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
                    .disabled(output == nil && error == nil)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let error { InlineNotice(message: error, kind: .error) }
            else if let output {
                ScrollView {
                    Text(output.isEmpty ? "No logs yet." : output)
                        .font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { ProgressView("Reading logs…") }
            Spacer(minLength: 0)
        }.padding(20).frame(width: 680, height: 430)
        .task(id: revision) {
            output = nil
            error = nil
            do {
                let result = try await app.dockerContainers.logs(for: container, connection: connection, app: app)
                var text = ContainerLogBuffer.sanitizedText(result.standardOutput)
                if !result.standardError.isEmpty {
                    if !text.isEmpty { text += "\n\nStandard error\n" }
                    text += ContainerLogBuffer.sanitizedText(result.standardError)
                }
                if result.outputTruncated { text += "\n(Output truncated.)" }
                output = text
            } catch { if !Task.isCancelled { self.error = ContainerLogBuffer.sanitizedText(error.localizedDescription) } }
        }
    }
}
