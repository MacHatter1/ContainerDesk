import SwiftUI
import UniformTypeIdentifiers
import ContainerDeskCore

struct BuildFeatureView: View {
    let store: AppStore
    @State private var contextURL: URL?
    @State private var dockerfileURL: URL?
    @State private var tags = ""
    @State private var buildArgs = ""
    @State private var secrets = ""
    @State private var platform = ""
    @State private var target = ""
    @State private var cpus = ""
    @State private var memory = ""
    @State private var outputType = "type=oci"
    @State private var forwardSSH = false
    @State private var pull = false
    @State private var noCache = false
    @State private var contextImporter = false
    @State private var dockerfileImporter = false
    private var operation: BuildOperationStore { store.buildOperations }
    @State private var formError: String?
    private var running: Bool { operation.isRunning }
    private var progress: String { operation.output }
    private var error: String? { formError ?? operation.error }
    @State private var builderDeleteRuntime: AppStore.ReviewedRuntime?
    @State private var showAdvanced = false
    @State private var showBuildArgs = false
    @State private var showSecrets = false
    @State private var builderStatus: BuildKitStatus?
    @State private var builderStatusLoaded = false
    @State private var builderStatusError: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(alignment: .top, spacing: 0) {
                ScrollView { buildForm.padding(16) }.frame(maxWidth: .infinity)
                builderPanel.frame(width: 250).padding([.vertical, .trailing], 16)
            }
            .frame(minHeight: 260, maxHeight: .infinity)
            Divider()
            // Keep the idle placeholder short so the form is not squeezed before any build runs.
            if progress.isEmpty && error == nil && !running {
                outputPanel.padding(16).frame(height: 120)
            } else {
                outputPanel.padding(16).frame(minHeight: 170, idealHeight: 235, maxHeight: .infinity)
            }
            HStack { Label(running ? "Running BuildKit operation" : "BuildKit image builder", systemImage: running ? "hammer.fill" : "shippingbox"); Spacer(); Button("Advanced Build Options…", systemImage: "slider.horizontal.3") { showAdvanced = true }.disabled(running) }
                .font(.caption).foregroundStyle(.secondary).padding(10).background(.bar)
        }
        .task { await refreshBuilderStatus() }
        .fileImporter(isPresented: $contextImporter, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in switch result { case .success(let urls): if let url = urls.first { contextURL = url }; case .failure(let error): formError = error.localizedDescription } }
        .fileImporter(isPresented: $dockerfileImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in switch result { case .success(let urls): dockerfileURL = urls.first; case .failure(let error): formError = error.localizedDescription } }
        .sheet(isPresented: $showAdvanced) { AdvancedCommandSheet(section: .builds, store: store) { _ in } }
        .onChange(of: store.managedStacks.runtimeScope) { _, _ in builderDeleteRuntime = nil }
        .confirmationDialog("Delete the image builder?", isPresented: Binding(get: { builderDeleteRuntime != nil }, set: { if !$0 { builderDeleteRuntime = nil } }), titleVisibility: .visible) {
            if let runtime = builderDeleteRuntime {
                Button("Delete Builder", role: .destructive) {
                    builderDeleteRuntime = nil
                    Task { await builderAction(["builder", "delete"], title: "Delete Image Builder", reviewedRuntime: runtime) }
                }
            }
            Button("Cancel", role: .cancel) { builderDeleteRuntime = nil }
        } message: { Text("The next build will recreate the builder container.") }
    }

    private var header: some View {
        WorkspaceHeader(title: "Build Images", subtitle: "BuildKit · Dockerfile or Containerfile · progress remains in this view", symbol: ContainerSection.builds.symbol, tint: ContainerSection.builds.tint) {
            Button {
                if running { operation.cancel() } else { startBuild() }
            } label: {
                Label(running ? "Cancel Operation" : "Build Image", systemImage: running ? "xmark.circle" : "hammer.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!running && (contextURL == nil || tags.lines.isEmpty))
            .help(buildDisabledReason ?? (running ? "Cancel the running operation" : "Build the image with BuildKit"))
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refreshBuilderStatus() } }.disabled(running)
        }
    }

    /// Says what is missing instead of leaving a silently disabled button.
    private var buildDisabledReason: String? {
        guard !running else { return nil }
        switch (contextURL == nil, tags.lines.isEmpty) {
        case (true, true): return "Choose a build folder and enter an image tag to build"
        case (true, false): return "Choose a build folder to build"
        case (false, true): return "Enter an image tag to build"
        case (false, false): return nil
        }
    }

    private var buildForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Build context") {
                // One label column so every value and field starts at the same edge.
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
                    GridRow {
                        formLabel("Context")
                        HStack {
                            if let contextURL {
                                Text(contextURL.path).lineLimit(1).truncationMode(.middle).font(.system(.callout, design: .monospaced)).help(contextURL.path)
                            } else {
                                Text("No folder selected").font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Choose…") { contextImporter = true }
                        }
                    }
                    GridRow {
                        formLabel("Dockerfile")
                        HStack {
                            Text(dockerfileURL?.lastPathComponent ?? "Default: Dockerfile or Containerfile").font(.callout).foregroundStyle(.secondary)
                                .help(dockerfileURL?.path ?? "The CLI uses Dockerfile, then Containerfile, from the build folder.")
                            Spacer()
                            Button("Choose…") { dockerfileImporter = true }
                        }
                    }
                    GridRow(alignment: .firstTextBaseline) {
                        formLabel("Tags")
                        TextField("Image tags", text: $tags, prompt: Text("app:latest, one tag per line"), axis: .vertical).lineLimit(2...4)
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .font(.system(.body, design: .monospaced))
                    }
                }
                .padding(.top, 5)
            }
            GroupBox("Build settings") {
                VStack(alignment: .leading, spacing: 9) {
                    DisclosureGroup("Build arguments", isExpanded: $showBuildArgs) {
                        TextField("KEY=value, one per line", text: $buildArgs, axis: .vertical).lineLimit(2...4).font(.system(.body, design: .monospaced))
                    }
                    .animation(ContainerDeskMotion.animation(reduceMotion: reduceMotion), value: showBuildArgs)
                    DisclosureGroup("Build secrets", isExpanded: $showSecrets) {
                        TextField("id=...,src=... or env=..., one per line", text: $secrets, axis: .vertical).lineLimit(2...4).font(.system(.body, design: .monospaced))
                    }
                    .animation(ContainerDeskMotion.animation(reduceMotion: reduceMotion), value: showSecrets)
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
                        GridRow {
                            formLabel("Platform")
                            TextField("Platform", text: $platform, prompt: Text("linux/arm64")).labelsHidden()
                            formLabel("Target")
                            TextField("Target", text: $target, prompt: Text("production")).labelsHidden()
                        }
                        GridRow {
                            formLabel("CPU limit")
                            TextField("CPU limit", text: $cpus, prompt: Text("2")).labelsHidden()
                            formLabel("Memory")
                            TextField("Memory", text: $memory, prompt: Text("2048MB")).labelsHidden()
                        }
                        GridRow {
                            formLabel("Output")
                            TextField("Output", text: $outputType, prompt: Text("type=oci or type=tar,dest=...")).labelsHidden()
                                .gridCellColumns(3)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    HStack {
                        Toggle("Pull base images", isOn: $pull)
                        Toggle("Disable cache", isOn: $noCache)
                        Toggle("Forward SSH agent", isOn: $forwardSSH)
                    }
                }
                .padding(.top, 5)
            }
            Text("Choose a build folder and image tag before building. Build arguments and secrets are hidden in Activity.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func formLabel(_ title: String) -> some View {
        Text(title).gridColumnAlignment(.trailing)
    }

    private var builderPanel: some View {
        AccentPanel(title: "BuildKit Builder", symbol: "shippingbox.fill", tint: .blue) {
            VStack(alignment: .leading, spacing: 10) {
            Text("Runs as a separate container with configurable CPU and memory limits.").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow { Text("State").foregroundStyle(.secondary); StateBadge(state: builderStateLabel) }
                GridRow { Text("CPU limit").foregroundStyle(.secondary); Text(builderStatus?.cpus.map { String($0) } ?? "—").monospacedDigit() }
                GridRow { Text("Memory limit").foregroundStyle(.secondary); Text(builderStatus?.memoryBytes.map { memorySizeLabel($0) } ?? "—").monospacedDigit() }
            }
            if let builderStatusError { Text(builderStatusError).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            // Equal-width buttons, like System's Administration panel.
            Button { Task { await builderAction(["builder", "start"], title: "Start Builder") } } label: {
                Label("Start Builder", systemImage: "play.fill").frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(running || !builderStatusLoaded || builderStatusError != nil || builderIsRunning)
            Button { Task { await builderAction(["builder", "stop"], title: "Stop Builder") } } label: {
                Label("Stop Builder", systemImage: "stop.fill").frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(running || !builderIsRunning)
            Button(role: .destructive) { builderDeleteRuntime = store.captureReviewedRuntime() } label: {
                Label("Delete Builder…", systemImage: "trash").frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(running)
            Spacer()
            Text("Builds use the selected folder as their working directory. The CLI finds Dockerfile first, then Containerfile.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var outputPanel: some View {
        AccentPanel(title: error == nil ? "Build output" : "Build needs attention", symbol: error == nil ? "terminal" : "exclamationmark.triangle.fill", tint: error == nil ? .teal : .red) {
          VStack(alignment: .leading, spacing: 6) {
            HStack { Spacer(); if running { ProgressView().controlSize(.small).transition(.opacity) } }
            if let error { InlineNotice(message: error, kind: .error).textSelection(.enabled) }
            GeometryReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    Text(progress.isEmpty ? "Build output appears here while the operation runs." : progress)
                        .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .topLeading)
                        .padding(9)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
          }
        }
        .animation(ContainerDeskMotion.animation(reduceMotion: reduceMotion), value: running)
    }

    private func startBuild() {
        guard let contextURL, !tags.lines.isEmpty else { return }
        formError = nil
        var args = ["build"]
        if let dockerfileURL { args += ["--file", dockerfileURL.path] }
        for tag in tags.lines { args += ["--tag", tag] }
        for line in FormInput.assignments(buildArgs) { args += ["--build-arg", line] }
        for line in FormInput.assignments(secrets) { args += ["--secret", line] }
        if forwardSSH { args += ["--ssh", "default"] }
        if !target.trimmedFormValue.isEmpty { args += ["--target", target.trimmedFormValue] }
        if !platform.trimmedFormValue.isEmpty { args += ["--platform", platform.trimmedFormValue] }
        if !cpus.trimmedFormValue.isEmpty { args += ["--cpus", cpus.trimmedFormValue] }
        if !memory.trimmedFormValue.isEmpty { args += ["--memory", memory.trimmedFormValue] }
        if let output = FormInput.assignments(outputType).first { args += ["--output", output] }
        if pull { args.append("--pull") }
        if noCache { args.append("--no-cache") }
        args.append(contextURL.path)
        let sensitive = FormInput.assignments(buildArgs).map(CommandRequest.assignmentRedaction)
        let request = CommandRequest(arguments: args, workingDirectory: contextURL, redactions: sensitive + FormInput.assignments(secrets), captureLimit: 1_000_000)
        operation.start(request, title: "Build Image", store: store) { succeeded in
            if succeeded { await store.refresh(.images, force: true) }
        }
    }

    private func builderAction(_ args: [String], title: String, reviewedRuntime: AppStore.ReviewedRuntime? = nil) async {
        formError = nil
        operation.start(CommandRequest(arguments: args), title: title, store: store, reviewedRuntime: reviewedRuntime) { _ in
            await refreshBuilderStatus()
        }
    }
    private func refreshBuilderStatus() async {
        builderStatusLoaded = false
        builderStatusError = nil
        do {
            let result = try await store.execute(CommandRequest(arguments: ["builder", "status", "--format", "json"], captureLimit: 200_000, suppressOutputEvents: true), title: "Builder Status")
            guard result.succeeded else { throw FeatureCommandError(result: result) }
            updateBuilderStatus(from: result.standardOutput)
        } catch {
            builderStatus = nil
            builderStatusLoaded = true
            builderStatusError = error.localizedDescription
        }
    }
    private func updateBuilderStatus(from output: String) {
        guard let data = output.data(using: .utf8), let decoded = try? JSONDecoder().decode([BuildKitStatus].self, from: data) else {
            builderStatus = nil
            builderStatusLoaded = true
            builderStatusError = "The builder returned status data that could not be read."
            return
        }
        builderStatus = decoded.first(where: { $0.id == "buildkit" })
        builderStatusLoaded = true
        builderStatusError = nil
    }
    private var builderStateLabel: String {
        if let state = builderStatus?.state { return state.capitalized }
        if builderStatusError != nil { return "Unknown" }
        return builderStatusLoaded ? "Not created" : "Checking…"
    }
    private var builderIsRunning: Bool { (builderStatus?.state ?? "").localizedCaseInsensitiveContains("running") }

}

private struct BuildKitStatus: Decodable {
    struct Configuration: Decodable {
        struct Resources: Decodable {
            let cpus: Int?
            let memoryInBytes: Int64?
        }
        let resources: Resources?
    }
    struct RuntimeStatus: Decodable {
        let state: String?
    }

    let id: String
    let configuration: Configuration?
    let status: RuntimeStatus?

    var state: String? { status?.state }
    var cpus: Int? { configuration?.resources?.cpus }
    var memoryBytes: Int64? { configuration?.resources?.memoryInBytes }
}

private extension String {
    var lines: [String] { split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
}
