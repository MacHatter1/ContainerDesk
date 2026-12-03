import AppKit
import SwiftUI
import ContainerDeskCore

struct FeatureNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    init(title: String, message: String) { self.title = title; self.message = message }
}

struct FeatureNoticeView: View {
    let notice: FeatureNotice
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(notice.title, systemImage: "info.circle.fill").font(.title3.weight(.semibold))
            Text(notice.message).foregroundStyle(.secondary).textSelection(.enabled)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22)
        .frame(minWidth: 340, maxWidth: 520)
    }
}

struct ResourceDetailPane: View {
    let resource: ResourceSummary
    let section: ContainerSection
    @Binding var tab: ResourceDetailTab
    @Binding var transientText: String
    let store: AppStore
    let limitsOperationInProgress: Bool
    @ObservedObject var activation: ResourceFeatureActivation
    var operationState: String?
    var actionsUnavailable = false
    @Bindable var detailState: ResourceDetailState = .init()
    var terminalSession: ContainerTerminalSession? = nil
    let currentResourceID: () -> String?

    private var isActive: Bool { activation.isActive }
    let onNotice: (FeatureNotice) -> Void
    let action: (ResourceActionKind) -> Void
    let onRun: (String) -> Void
    let onEditLimits: () -> Void

    @State private var detailHeaderWidth: CGFloat = 0
    @State private var refreshTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            detailHeader
            tabBar
            Divider()
            Group {
                switch tab {
                case .overview: overview
                case .logs: logsPanel
                case .terminal: terminalPanel
                case .stats: statsPanel
                case .inspect: inspectPanel
                case .files: ScrollView { filesPanel }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: tab) { oldValue, _ in
            cancelLoad()
            transientText = ""
            if oldValue == .logs { cancelFollowLogs() }
        }
        .onChange(of: resource.id) { _, _ in cancelLoad(); transientText = "" }
        .onChange(of: isActive) { _, active in
            if !active { cancelLoad(); cancelFollowLogs() }
        }
        .onDisappear { cancelLoad(); cancelFollowLogs() }
        .task(id: "\(resource.id)-\(tab.rawValue)-\(detailState.followLogs)-\(isActive)") {
            guard isActive else { return }
            if tab == .logs || tab == .inspect { await load() }
        }
    }

    private var detailHeader: some View {
        Group {
            if detailHeaderWidth < 900 {
                VStack(alignment: .leading, spacing: 8) {
                    detailIdentity.frame(maxWidth: .infinity, alignment: .leading)
                    detailActions.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 12) {
                    detailIdentity
                        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
                    detailActions
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailHeaderWidth = $0 }
        .buttonStyle(.bordered)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var detailIdentity: some View {
        HStack(spacing: 12) {
            Image(systemName: section.symbol).font(.title2).foregroundStyle(.tint).frame(width: 36, height: 36).background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                // The badge follows the title rather than sitting at the far edge beside the buttons.
                HStack(spacing: 8) {
                    Text(resource.title).font(.headline).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if let state = resource.state { StateBadge(state: operationState ?? state).fixedSize(horizontal: true, vertical: false) }
                    Spacer(minLength: 0)
                }
                if let identitySubtitle {
                    Text(identitySubtitle).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
        }
    }

    /// Image lists report their creation time as an ISO 8601 subtitle.
    private var imageCreatedDate: Date? {
        guard let subtitle = resource.subtitle else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: subtitle) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: subtitle)
    }

    /// Avoids repeating the name when a resource's ID is the same string.
    private var identitySubtitle: String? {
        if section == .images { return resource.details.imageReference ?? resource.id }
        if let subtitle = resource.subtitle, subtitle != resource.title { return subtitle }
        if resource.id != resource.title { return resource.id }
        return resource.details.imageReference
    }

    @ViewBuilder private var detailActions: some View {
        HStack(spacing: 8) {
            if section == .containers {
                Button("Start", systemImage: "play.fill") { action(.start) }.disabled((resource.state ?? "").lowercased().contains("running") || limitsOperationInProgress || actionsUnavailable)
                Button("Restart", systemImage: "arrow.clockwise") { action(.restart) }.disabled(!(resource.state ?? "").lowercased().contains("running") || limitsOperationInProgress || actionsUnavailable)
                Button("Stop", systemImage: "stop.fill", role: .destructive) { action(.stop) }.disabled(!(resource.state ?? "").lowercased().contains("running") || limitsOperationInProgress || actionsUnavailable)
                Button("Edit Limits…", systemImage: "slider.horizontal.3", action: onEditLimits)
                    .disabled(store.cliPath != nil || store.limitsOperationContainerID != nil || actionsUnavailable)
                    .help(store.cliPath != nil ? "Edit Limits requires the default Apple Container CLI; a CLI override is active" : store.limitsOperationContainerID != nil ? "A container limits recreation is already in progress" : "Recreate this container with new CPU and memory limits")
            } else if section == .images {
                Button("Run", systemImage: "play.fill") { onRun(resource.details.imageReference ?? resource.title) }.disabled(actionsUnavailable)
                Button("Push", systemImage: "arrow.up.circle") { action(.push) }.disabled(actionsUnavailable)
                Menu {
                Button("Save Archive…", systemImage: "square.and.arrow.down") { action(.save) }.disabled(actionsUnavailable)
                    Button("Add Tag…", systemImage: "tag") { action(.tag) }.disabled(actionsUnavailable)
                } label: { MoreActionsLabel() }.moreActionsMenuStyle().help("More image actions").accessibilityLabel("More image actions")
            } else if section == .machines {
                Button("Stop", systemImage: "stop.fill", role: .destructive) { action(.stop) }.disabled(actionsUnavailable)
            }
            let refresh = Button {
                refreshTask?.cancel()
                let selectedTab = tab
                refreshTask = Task {
                    if selectedTab == .overview { await store.refresh(section, force: true) }
                    else { await load() }
                }
            } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh details").accessibilityLabel("Refresh details")
            if tab == .overview || tab == .inspect || tab == .logs {
                refresh.disabled(detailState.isLoading)
            } else {
                refresh.hidden()
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var tabBar: some View {
        DetailTabStrip(selection: Binding(
            get: { tab.rawValue },
            set: { value in
                if let selected = ResourceDetailTab(rawValue: value) {
                    tab = selected
                    detailState.error = nil
                }
            }
        ), tabs: availableTabs.map(\.rawValue))
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder private var overview: some View {
        if section == .images { imageOverview }
        else { resourceOverview }
    }

    private var resourceOverview: some View {
        Form {
            // The header already shows the name and state, so only identity it lacks is listed here.
            if resource.id != resource.title || resource.subtitle.map({ $0 != resource.title }) == true {
                Section("Resource") {
                    if resource.id != resource.title { LabeledContent("Identifier", value: resource.id).textSelection(.enabled) }
                    if let subtitle = resource.subtitle, subtitle != resource.title { LabeledContent("Details", value: subtitle) }
                }
            }
            Section {
                if let details = resource.details.imageReference { LabeledContent("Image", value: details) }
                if let platform = resource.details.platform { LabeledContent("Platform", value: platform) }
                if let size = resource.details.sizeBytes { LabeledContent("Size", value: fileSizeLabel(size)) }
                if let digest = resource.details.digest { LabeledContent("Digest", value: digest).textSelection(.enabled) }
                if let driver = resource.details.driver { LabeledContent("Driver", value: driver) }
                if let subnet = resource.details.ipv4Subnet { LabeledContent("IPv4 Subnet", value: subnet) }
                if let count = resource.details.cpuCount { LabeledContent("CPUs", value: "\(count)") }
                if let memory = resource.details.memoryBytes ?? resource.details.memoryLimitBytes { LabeledContent("Memory", value: memorySizeLabel(memory)) }
                if let username = resource.details.registryUsername { LabeledContent("Username", value: username) }
                if section == .containers {
                    ForEach(resource.details.publishedPorts) { port in LabeledContent("Port", value: port.hostPort.map { "\($0) → \(port.containerPort)/\(port.proto ?? "tcp")" } ?? "\(port.containerPort)/\(port.proto ?? "tcp")") }
                }
            }
            if !resource.details.labels.isEmpty {
                Section("Labels") { ForEach(resource.details.labels.keys.sorted(), id: \.self) { key in LabeledContent(key, value: resource.details.labels[key] ?? "") } }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }

    /// Same grouped label/value form as the other resource overviews, instead of a card grid
    /// whose tall cells spread six fields over the whole pane.
    private var imageOverview: some View {
        Form {
            Section("Image") {
                LabeledContent("Repository", value: resource.details.imageRepository ?? resource.title)
                if let imageTag = resource.details.imageTag {
                    LabeledContent("Tag") { tagChip(imageTag) }
                }
                LabeledContent("Platform", value: resource.details.platform ?? "—")
                LabeledContent("Size", value: resource.details.sizeBytes.map { fileSizeLabel($0) } ?? "—")
                if let created = imageCreatedDate {
                    LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Section("Identity") {
                LabeledContent("Digest") {
                    Text(resource.details.digest ?? "—").font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
                }
                if resource.id != resource.details.digest {
                    LabeledContent("Identifier") {
                        Text(resource.id).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }

    private func tagChip(_ tag: String) -> some View {
        Text(tag).font(.caption.monospaced()).padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.12), in: Capsule()).foregroundStyle(.tint)
    }

    private var availableTabs: [ResourceDetailTab] {
        ResourceDetailTab.available(for: section)
    }

    private var logsPanel: some View {
        VStack(spacing: 8) {
            HStack {
                Label("Container Logs", systemImage: "text.alignleft").font(.headline)
                TextField("Search logs", text: $detailState.logQuery).textFieldStyle(.roundedBorder).frame(maxWidth: 210)
                Spacer(minLength: 12)
                Toggle("Follow", isOn: $detailState.followLogs).toggleStyle(.switch)
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(visibleText, forType: .string)
                }.disabled(visibleText.isEmpty)
            }
            outputText
        }
        .padding(12)
    }

    private var statsPanel: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                ContainerMetricsHistoryView(containerID: resource.id, monitoring: store.monitoring, isActive: isActive)
                ContainerStatsSummaryView(resource: resource, store: store)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var terminalPanel: some View {
        Group {
            if store.limitsOperationContainerID != nil {
                ContentUnavailableView("Limits Change in Progress", systemImage: "terminal", description: Text("The terminal will be available when the container limits change finishes."))
            } else if section == .containers {
                ContainerTerminalView(arguments: ["exec", "--interactive", "--tty", resource.id, "/bin/sh"], runtimeOperations: store.runtimeOperations, executablePath: store.cliPath, session: terminalSession)
            } else if section == .machines {
                ContainerTerminalView(arguments: ["machine", "run", "--name", resource.id], runtimeOperations: store.runtimeOperations, executablePath: store.cliPath, session: terminalSession)
            } else {
                ContentUnavailableView("Terminal Unavailable", systemImage: "terminal", description: Text("A terminal is available for running containers and Linux machines."))
            }
        }
    }

    private var filesPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text("Container file transfer").font(.headline); Spacer(); if detailState.fileOperationRunning { ProgressView().controlSize(.small) } }
            Text("Copy files between this Mac and the running container. Choose the source and destination paths below.")
                .font(.caption).foregroundStyle(.secondary)
            Label("A mounted volume can hide files copied into its mount path. Use the volume workflow or choose an unmounted container path.", systemImage: "externaldrive.badge.exclamationmark")
                .font(.caption).foregroundStyle(.secondary)
            // From/To labels: the fields start filled in, so placeholders alone did not say which path was which.
            GroupBox("Mac to container") {
                VStack(alignment: .leading, spacing: 8) {
                    transferRow("From") {
                        TextField("Local source path", text: $detailState.hostPath, prompt: Text("~/Desktop/config.json")).labelsHidden()
                        Button("Choose…") { detailState.fileImporter = true }
                    }
                    transferRow("To") {
                        TextField("Container destination path", text: $detailState.containerDestinationPath, prompt: Text("/etc/app/")).labelsHidden()
                    }
                    transferRow("") {
                        Button("Copy to Container", systemImage: "arrow.right") { Task { await copyToContainer() } }
                            .disabled(detailState.hostPath.isEmpty || detailState.containerDestinationPath.isEmpty || detailState.fileOperationRunning)
                    }
                }.padding(.top, 5)
            }
            GroupBox("Container to Mac") {
                VStack(alignment: .leading, spacing: 8) {
                    transferRow("From") {
                        TextField("Container source path", text: $detailState.containerSourcePath, prompt: Text("/var/log/app.log")).labelsHidden()
                    }
                    transferRow("To") {
                        TextField("Mac destination path", text: $detailState.hostDestinationPath, prompt: Text("~/Downloads/")).labelsHidden()
                        Button("Choose…") { chooseHostDestination() }
                    }
                    transferRow("") {
                        Button("Copy to Mac", systemImage: "arrow.left") { Task { await copyFromContainer() } }
                            .disabled(detailState.hostDestinationPath.isEmpty || detailState.containerSourcePath.isEmpty || detailState.fileOperationRunning)
                    }
                }.padding(.top, 5)
            }
            HStack {
                Button("Export Filesystem as Tar…", systemImage: "archivebox") { exportContainer() }.disabled(detailState.fileOperationRunning)
                Spacer()
                Button("List Root Files", systemImage: "list.bullet") { Task { await loadRootFiles() } }.disabled(detailState.fileOperationRunning)
            }
            if !detailState.fileOutput.isEmpty {
                ScrollView([.horizontal, .vertical]) { Text(detailState.fileOutput).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8) }
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8)).frame(minHeight: 90)
            }
            if let currentError = detailState.error { Text(currentError).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 14)
        .fileImporter(isPresented: $detailState.fileImporter, allowedContentTypes: [.content, .data], allowsMultipleSelection: false) { result in
            switch result { case .success(let urls): if let url = urls.first { detailState.hostPath = url.path }; case .failure(let issue): detailState.error = issue.localizedDescription }
        }
    }

    private func transferRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 40, alignment: .trailing).accessibilityHidden(label.isEmpty)
            content()
        }
    }

    private func copyToContainer() async {
        await runFileCommand(["copy", localPath(detailState.hostPath), "\(resource.id):\(detailState.containerDestinationPath)"], title: "Copy File to Container")
    }
    private func copyFromContainer() async {
        await runFileCommand(["copy", "\(resource.id):\(detailState.containerSourcePath)", localPath(detailState.hostDestinationPath)], title: "Copy File from Container")
    }
    private func loadRootFiles() async {
        await runFileCommand(["exec", resource.id, "ls", "-la", "/"], title: "List Container Files")
    }
    private func runFileCommand(_ arguments: [String], title: String) async {
        detailState.fileOperationRunning = true; detailState.error = nil; detailState.fileOutput = ""
        do {
            let result = try await store.execute(CommandRequest(arguments: arguments, captureLimit: 200_000, suppressOutputEvents: true), title: title)
            detailState.fileOutput = result.standardOutput + (result.standardError.isEmpty ? "" : "\n" + result.standardError)
            guard result.succeeded else { throw FeatureCommandError(result: result) }
        } catch let issue { detailState.error = issue.localizedDescription }
        detailState.fileOperationRunning = false
    }
    private func chooseHostDestination() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "container-file"
        if panel.runModal() == .OK, let url = panel.url { detailState.hostDestinationPath = url.path }
    }
    private func exportContainer() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.archive]
        panel.nameFieldStringValue = "\(resource.title).tar"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await runFileCommand(["export", "--output", url.path, resource.id], title: "Export Container Filesystem") }
    }

    private func localPath(_ value: String) -> String { (value as NSString).expandingTildeInPath }

    private var inspectPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let backend = detailState.inspectBackend {
                    Label(backend == .nativeAPI ? "Native API" : (detailState.inspectFallbackReason == nil ? "Container CLI" : "CLI fallback"), systemImage: backend == .nativeAPI ? "bolt.horizontal.circle" : "terminal")
                }
                Label("Environment values are redacted", systemImage: "eye.slash")
            }
            .font(.caption).foregroundStyle(.secondary)
            if let fallbackReason = detailState.inspectFallbackReason { Text(fallbackReason).font(.caption).foregroundStyle(.secondary) }
            outputText
        }
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private func outputPanel(title: String, command: [String], sensitive: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(title).font(.headline); Spacer(); if detailState.isLoading { ProgressView().controlSize(.small) } }
            outputText
        }
        .padding(.horizontal)
    }

    @ViewBuilder private var outputText: some View {
        if let currentError = detailState.error { ContentUnavailableView("Command Failed", systemImage: "exclamationmark.triangle", description: Text(currentError)) }
        else if transientText.isEmpty {
            if detailState.isLoading { ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { ContentUnavailableView("No Output", systemImage: "text.alignleft") }
        }
        else {
            GeometryReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    Text(visibleText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: proxy.size.width, alignment: .leading)
                        .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var visibleText: String {
        guard tab == .logs, !detailState.logQuery.isEmpty else { return transientText }
        return transientText.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(detailState.logQuery) }.joined(separator: "\n")
    }

    private func load() async {
        let requestedTab = tab
        let requestedResourceID = resource.id
        let token = UUID()
        detailState.loadToken = token
        func isCurrentLoad() -> Bool {
            !Task.isCancelled && detailState.loadToken == token && tab == requestedTab && currentResourceID() == requestedResourceID
        }
        defer {
            if detailState.loadToken == token { detailState.isLoading = false; detailState.loadToken = nil }
        }
        var loadOperationID: UUID?
        defer {
            if let loadOperationID {
                store.cancelOperation(loadOperationID)
                if detailState.operationID == loadOperationID { detailState.operationID = nil }
            }
        }
        detailState.isLoading = true
        detailState.error = nil
        transientText = ""
        if requestedTab == .inspect { detailState.inspectBackend = nil; detailState.inspectFallbackReason = nil }
        let request: CommandRequest
        switch requestedTab {
        case .logs:
            let source: LogRequestBuilder.Source = section == .machines ? .machine(resource.id) : .container(resource.id)
            request = LogRequestBuilder.make(source: source, mode: detailState.followLogs ? .follow : .snapshot)
        case .stats: detailState.isLoading = false; return
        case .inspect:
            guard let inspection = ResourceActionRouting.inspectionArguments(section: section, target: resource.id) else {
                detailState.isLoading = false
                detailState.error = "This resource does not support inspection."
                return
            }
            request = CommandRequest(arguments: inspection, captureLimit: 500_000, suppressOutputEvents: true)
        default: detailState.isLoading = false; return
        }
        do {
            if requestedTab == .logs && detailState.followLogs {
                transientText = ""
                let ownedStream = store.streamWithID(request, title: "Follow Container Logs")
                loadOperationID = ownedStream.operationID
                detailState.operationID = loadOperationID
                var buffer = ContainerLogBuffer()
                defer {
                    if isCurrentLoad() {
                        buffer.finishAll()
                        appendTransient(buffer.takeText())
                    }
                }
                for try await event in ownedStream.events {
                    try Task.checkCancellation()
                    guard isCurrentLoad() else { break }
                    switch event {
                    case .standardOutput(let chunk): buffer.append(chunk, containerID: requestedResourceID)
                    case .standardError(let chunk): buffer.append(chunk, containerID: requestedResourceID, stderr: true)
                    case .completed(let result): if !result.succeeded { throw FeatureCommandError(result: result) }
                    }
                    appendTransient(buffer.takeText())
                }
            } else {
                if requestedTab == .inspect, section == .containers {
                    let result = try await store.inspectContainer(id: resource.id)
                    try Task.checkCancellation()
                    guard isCurrentLoad() else { return }
                    detailState.inspectBackend = result.backend
                    detailState.inspectFallbackReason = result.fallbackReason
                    transientText = result.value.json
                } else {
                    let result = try await store.client.run(request)
                    try Task.checkCancellation()
                    guard isCurrentLoad() else { return }
                    guard result.succeeded else { throw FeatureCommandError(result: result) }
                    // Raw inspect bytes are never kept in view state; persist only the sanitized rendering.
                    transientText = requestedTab == .inspect ? InspectRedactor.redact(result.standardOutput) : ContainerLogBuffer.sanitizedText(result.standardOutput)
                    if requestedTab == .inspect { detailState.inspectBackend = .cli; detailState.inspectFallbackReason = nil }
                }
            }
        } catch is CancellationError {
            if let loadOperationID {
                store.cancelOperation(loadOperationID)
                if detailState.operationID == loadOperationID { detailState.operationID = nil }
            }
        } catch let issue {
            if isCurrentLoad() {
                detailState.error = requestedTab == .logs ? ContainerLogBuffer.sanitizedText(issue.localizedDescription) : issue.localizedDescription
            }
        }
        if detailState.operationID == loadOperationID { detailState.operationID = nil }
    }

    private func cancelLoad() {
        refreshTask?.cancel()
        refreshTask = nil
        detailState.loadToken = nil
        detailState.isLoading = false
    }

    private func cancelFollowLogs() {
        guard let activeOperationID = detailState.operationID else { return }
        store.cancelOperation(activeOperationID)
        detailState.operationID = nil
    }

    private func appendTransient(_ chunk: String) {
        if !chunk.isEmpty { BoundedText.append(chunk, to: &transientText) }
    }
}

enum InspectRedactor {
    static func redact(_ source: String) -> String {
        (try? ResourceJSONRedactor.redact(source)) ?? "(Inspect output hidden because it could not be safely redacted.)"
    }
}
