import SwiftUI
import ContainerDeskCore

struct SystemFeatureView: View {
    let store: AppStore
    @Environment(\.openCleanup) private var openCleanup

    @State private var panel = SystemPanelStore()
    private var output: String { panel.output }
    private var diskUsage: SystemDiskUsage? { panel.diskUsage }
    private var displayError: String? { error ?? panel.error }
    private var isBusy: Bool { busy || panel.isLoading }
    @State private var actions = SystemActionStore()
    private var error: String? { actions.error }
    private var busy: Bool { actions.isRunning }
    @State private var showStopConfirmation = false
    @State private var stopReview: SystemStopReview?
    @State private var showDNSCreate = false
    @State private var showDNSDelete = false
    @State private var showDNSDeleteConfirmation = false
    @State private var dnsDeleteReview: SystemDNSRemovalReview?
    @State private var showKernelSheet = false
    @State private var domain = ""
    @State private var localhost = ""
    @State private var kernelPath = ""
    @State private var archivePath = ""
    @State private var archiveDigest = ""
    @State private var kernelArch = "arm64"
    @State private var installRecommended = true
    @State private var forceKernel = false
    @State private var showAdvanced = false
    @State private var selectedSystemTab = "Disk Usage"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WorkspaceHeader(title: "System", subtitle: "Service, kernel, DNS and storage", symbol: ContainerSection.system.symbol, tint: ContainerSection.system.tint) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refreshCurrentScreen() } }
                    .disabled(busy)
                    .help("Refresh runtime and system information")
                Menu {
                    Button("Advanced System Commands…", systemImage: "terminal") { showAdvanced = true }
                    Divider()
                    Button("Add DNS Domain…", systemImage: "plus") { domain = ""; localhost = ""; showDNSCreate = true }
                    Button("Remove DNS Domain…", systemImage: "minus.circle") { showDNSDelete = true }
                    Button("Install Recommended Kernel…", systemImage: "arrow.down.circle") { installRecommended = true; showKernelSheet = true }
                } label: { MoreActionsLabel() }
                .moreActionsMenuStyle()
                .help("System actions")
                .accessibilityLabel("System actions")
            }
            HStack(alignment: .top, spacing: 14) {
                serviceCard.frame(maxWidth: .infinity)
                quickActions
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            systemTabs
            selectedPanel
            footer
        }
        .task(id: selectedSystemTab) { await refreshCurrentScreen() }
        .sheet(isPresented: $showDNSCreate) { dnsCreateSheet }
        .sheet(isPresented: $showDNSDelete) { dnsDeleteSheet }
        .sheet(isPresented: $showKernelSheet) { kernelSheet }
        .sheet(isPresented: $showAdvanced) { AdvancedCommandSheet(section: .system, store: store) { _ in } }
        .confirmationDialog("Stop Apple container services?", isPresented: $showStopConfirmation, titleVisibility: .visible) {
            Button("Stop Services", role: .destructive) {
                guard let review = stopReview else { return }
                stopReview = nil
                Task { await run(review.request, title: "Stop Container Services", reviewedRuntime: review.runtime) }
            }
            Button("Cancel", role: .cancel) { stopReview = nil }
        } message: { Text(SystemServiceActions.stopConfirmation) }
    }

    private var serviceCard: some View {
        AccentPanel(title: "Runtime service", symbol: "power.circle.fill", tint: runtimeIsRunning ? .green : .orange) {
            VStack(spacing: 9) {
                systemValueRow("Status") {
                    HStack(spacing: 7) {
                        Circle().fill(runtimeIsRunning ? .green : .secondary).frame(width: 7, height: 7)
                        Text(runtimeStatusLabel).foregroundStyle(.primary)
                    }
                }
                systemValueRow("Version") { Text(store.runtimeVersionLabel ?? "—").foregroundStyle(.primary) }
                systemValueRow("Architecture") { Text(hostArchitecture).font(.system(.body, design: .monospaced)).foregroundStyle(.primary) }
                Divider().padding(.vertical, 3)
                HStack(spacing: 10) {
                    Button("Start Services", systemImage: "play.fill") {
                        Task { await run(["system", "start", "--disable-kernel-install"], title: "Start Container Services") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || runtimeIsRunning)
                    Button("Stop Services", systemImage: "stop.fill") {
                        stopReview = SystemStopReview(runtime: store.captureReviewedRuntime())
                        showStopConfirmation = true
                    }
                        .disabled(busy || !runtimeIsRunning || store.limitsOperationContainerID != nil)
                }
                .controlSize(.regular)
            }
        }
    }

    private var systemTabs: some View {
        DetailTabStrip(selection: $selectedSystemTab, tabs: ["Disk Usage", "System Logs", "DNS Domains", "Properties", "Kernel"])
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .onChange(of: selectedSystemTab) { _, tab in if tab == "Kernel" { showKernelSheet = true } }
    }

    private var runtimeIsRunning: Bool {
        store.runtimeIsConnected
    }

    private var runtimeStatusLabel: String {
        store.runtimeStateLabel
    }

    private var hostArchitecture: String {
        store.runtimeStatusSummary?.architecture ?? {
            #if arch(arm64)
            "arm64"
            #else
            "unknown"
            #endif
        }()
    }

    private var selectedTabSymbol: String {
        switch selectedSystemTab {
        case "System Logs": "text.alignleft"
        case "DNS Domains": "network"
        case "Properties": "slider.horizontal.3"
        case "Kernel": "cpu"
        default: "externaldrive"
        }
    }

    private func systemValueRow<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            value().frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.body)
    }

    private static func byteCount(_ bytes: Int64) -> String { fileSizeLabel(bytes) }

    private func refreshCurrentScreen() async {
        let tab = selectedSystemTab
        actions.clearError()
        await panel.load(tab: tab) { request, title in
            try await store.execute(request, title: title)
        }
        guard !Task.isCancelled, selectedSystemTab == tab else { return }
        await store.refreshSystemVersion()
    }

    @ViewBuilder private var selectedPanel: some View {
        if selectedSystemTab == "Disk Usage" {
            diskUsagePanel
        } else {
            outputPanel
        }
    }

    private var diskUsagePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if panel.isLoading && diskUsage == nil {
                ProgressView("Reading disk usage…").frame(maxWidth: .infinity, minHeight: 180, alignment: .center)
            } else if let error = displayError {
                ContentUnavailableView("Disk Usage Unavailable", systemImage: "externaldrive.badge.exclamationmark", description: Text(error))
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else if let diskUsage {
                diskUsageRows(diskUsage)
            } else {
                ContentUnavailableView("No Disk Usage Data", systemImage: "externaldrive", description: Text("Refresh to query the runtime."))
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func diskUsageRows(_ usage: SystemDiskUsage) -> some View {
        let rows = [
            SystemDiskUsageRow(title: "Images", usage: usage.images, symbol: ContainerSection.images.symbol, color: ContainerSection.images.tint),
            SystemDiskUsageRow(title: "Containers", usage: usage.containers, symbol: ContainerSection.containers.symbol, color: ContainerSection.containers.tint),
            SystemDiskUsageRow(title: "Volumes", usage: usage.volumes, symbol: ContainerSection.volumes.symbol, color: ContainerSection.volumes.tint),
        ]
        let totalBytes = usage.total ?? rows.compactMap(\.sizeInBytes).reduce(Int64(0), +)
        return AccentPanel(title: "Disk usage", symbol: "externaldrive.fill", tint: .blue) {
            VStack(spacing: 0) {
                HStack {
                    Text("Type").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Count").frame(width: 100, alignment: .leading)
                    Text("Size").frame(width: 130, alignment: .trailing)
                    Text("Reclaimable").frame(width: 130, alignment: .trailing)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                ForEach(rows) { row in
                    HStack {
                        Label(row.title, systemImage: row.symbol).frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.count.map { $0.formatted() } ?? "—").frame(width: 100, alignment: .leading).monospacedDigit()
                        Text(row.sizeInBytes.map(Self.byteCount) ?? "—").frame(width: 130, alignment: .trailing).monospacedDigit()
                        Text(row.reclaimable.map { $0 == 0 ? "None" : Self.byteCount($0) } ?? "—").frame(width: 130, alignment: .trailing).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    Divider()
                }
            }
            HStack {
                Text("\(Self.byteCount(totalBytes)) reported").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Review Cleanup", systemImage: "sparkles") { openCleanup(nil) }
                    .buttonStyle(.bordered)
                if isBusy { ProgressView().controlSize(.small) }
            }
        }
        .padding(.top, 2)
    }

    private var quickActions: some View {
        AccentPanel(title: "Administration", symbol: "slider.horizontal.3", tint: .purple) {
            VStack(alignment: .leading, spacing: 8) {
                // Equal-width, leading-aligned buttons read as one group instead of a ragged stack.
                Group {
                    Button { domain = ""; localhost = ""; showDNSCreate = true } label: {
                        Label("Add DNS Domain…", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { showDNSDelete = true } label: {
                        Label("Remove DNS Domain…", systemImage: "minus").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { installRecommended = true; showKernelSheet = true } label: {
                        Label("Install Recommended Kernel…", systemImage: "arrow.down.circle").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(busy)
                }
                .controlSize(.large)
                Text("DNS changes require administrator approval.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .frame(minWidth: 240, idealWidth: 290, maxWidth: 340, alignment: .topLeading)
    }

    private func systemActionCard(_ title: String, detail: String, symbol: String, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            VStack(alignment: .leading, spacing: 9) {
                Image(systemName: symbol).font(.title3).foregroundStyle(.tint)
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 94, alignment: .leading)
            .padding(13)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private var outputPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(displayError == nil ? selectedSystemTab : "\(selectedSystemTab) unavailable").font(.headline); Spacer(); if isBusy { ProgressView().controlSize(.small) } }
            if displayError != nil || !output.isEmpty {
                Text(displayError ?? output).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                    .padding(10).background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("Choose a system action to view its result.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 10)
    }

    private var footer: some View {
        HStack {
            Label(runtimeIsRunning ? "Runtime connected" : runtimeStatusLabel, systemImage: runtimeIsRunning ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(runtimeIsRunning ? .green : .secondary)
            Spacer()
            if isBusy { ProgressView().controlSize(.small) }
            Text("System state is queried live").foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var dnsCreateSheet: some View {
        NavigationStack {
            Form {
                Section("Domain") {
                    TextField("Domain name", text: $domain, prompt: Text("app.test"))
                    TextField("Redirect to localhost (optional)", text: $localhost, prompt: Text("127.0.0.1 or ::1"))
                }
                Section { Text("The app validates the domain and optional IP address, then requests administrator approval for this DNS action only.").font(.caption).foregroundStyle(.secondary) }
                if let error { Section { InlineNotice(message: error, kind: .error) } }
            }.formStyle(.grouped).navigationTitle("Add Local DNS Domain")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showDNSCreate = false } }
                ToolbarItem(placement: .confirmationAction) { Button("Add Domain") { Task { await createDNS() } }.buttonStyle(.borderedProminent).disabled(busy || domain.trimmedFormValue.isEmpty) }
            }
        }.frame(minWidth: 430, minHeight: 250)
    }

    private var dnsDeleteSheet: some View {
        NavigationStack {
            Form {
                Section("Domain") { TextField("Domain name", text: $domain, prompt: Text("app.test")) }
                Section { Text("This removes the local DNS configuration and requires administrator approval.").font(.caption).foregroundStyle(.secondary) }
                if let error { Section { InlineNotice(message: error, kind: .error) } }
            }.formStyle(.grouped).navigationTitle("Remove Local DNS Domain")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dnsDeleteReview = nil; showDNSDelete = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Remove…", role: .destructive) {
                        dnsDeleteReview = actions.reviewDNSRemoval(domain: domain, store: store)
                        showDNSDeleteConfirmation = dnsDeleteReview != nil
                    }.disabled(busy || domain.trimmedFormValue.isEmpty)
                }
            }
            .confirmationDialog("Remove \(dnsDeleteReview?.domainName ?? "") from local DNS?", isPresented: $showDNSDeleteConfirmation, titleVisibility: .visible) {
                Button("Remove Domain", role: .destructive) {
                    guard let review = dnsDeleteReview else { return }
                    dnsDeleteReview = nil
                    Task { await deleteDNS(review) }
                }
                Button("Cancel", role: .cancel) { dnsDeleteReview = nil }
            } message: {
                Text("This removes the named local DNS domain and then requests administrator approval.")
            }
        }.frame(minWidth: 430, minHeight: 220)
    }

    private var kernelSheet: some View {
        NavigationStack {
            Form {
                Section("Kernel source") {
                    Toggle("Download recommended kernel", isOn: $installRecommended)
                    if !installRecommended {
                        TextField("Kernel binary path", text: $kernelPath, prompt: Text("/path/to/vmlinux"))
                        TextField("Archive path or URL (optional)", text: $archivePath)
                        TextField("Remote archive SHA-256 digest", text: $archiveDigest, prompt: Text("sha256:<hex>"))
                        Picker("Architecture", selection: $kernelArch) { Text("Apple Silicon (arm64)").tag("arm64"); Text("Intel (amd64)").tag("amd64") }
                        Toggle("Overwrite existing kernel", isOn: $forceKernel)
                    }
                }
                Section { Text("Installing the recommended kernel uses the CLI’s built-in download. Remote archives require an explicit digest.").font(.caption).foregroundStyle(.secondary) }
                if let error { Section { InlineNotice(message: error, kind: .error) } }
            }.formStyle(.grouped).navigationTitle("Set Default Kernel")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showKernelSheet = false } }
                ToolbarItem(placement: .confirmationAction) { Button("Install Kernel…") { Task { await setKernel() } }.buttonStyle(.borderedProminent).disabled(busy || (!installRecommended && kernelPath.isEmpty && archivePath.isEmpty)) }
            }
        }.frame(minWidth: 480, minHeight: 340)
    }

    @discardableResult private func run(_ arguments: [String], title: String) async -> Bool {
        await run(CommandRequest(arguments: arguments, captureLimit: 500_000, suppressOutputEvents: true), title: title, reviewedRuntime: store.captureReviewedRuntime())
    }

    @discardableResult private func run(_ request: CommandRequest, title: String, reviewedRuntime: AppStore.ReviewedRuntime) async -> Bool {
        let tab = selectedSystemTab
        return await actions.perform {
            panel.showActionOutput("")
            let result = try await store.execute(request, title: title, reviewedRuntime: reviewedRuntime)
            if selectedSystemTab == tab { panel.showActionOutput(request.sanitizeOutput(result.standardOutput + (result.standardError.isEmpty ? "" : "\n" + result.standardError))) }
            guard result.succeeded else { throw FeatureCommandError(result: result) }
            if request.arguments.contains("start") || request.arguments.contains("stop") { await store.refreshSystemVersion() }
        }
    }
    private func createDNS() async {
        await actions.perform {
            let value = try await store.executePrivilegedDNS(.create(domainName: domain.trimmedFormValue, localhost: localhost.trimmedFormValue.isEmpty ? nil : localhost.trimmedFormValue))
            panel.output = value.isEmpty ? "DNS domain added." : value; showDNSCreate = false
            await refreshCurrentScreen()
        }
    }
    private func deleteDNS(_ review: SystemDNSRemovalReview) async {
        await actions.perform {
            let value = try await store.executePrivilegedDNS(review.action)
            panel.output = value.isEmpty ? "DNS domain removed." : value; showDNSDelete = false
            await refreshCurrentScreen()
        }
    }
    private func setKernel() async {
        guard !busy else { return }
        var args = ["system", "kernel", "set"]
        if installRecommended { args.append("--recommended") }
        else {
            args += ["--arch", kernelArch]
            if !kernelPath.isEmpty { args += ["--binary", kernelPath] }
            if !archivePath.isEmpty { args += ["--tar", archivePath] }
            if !archiveDigest.trimmedFormValue.isEmpty { args += ["--digest", archiveDigest.trimmedFormValue] }
            if forceKernel { args.append("--force") }
        }
        if await run(args, title: "Set Default Kernel") { showKernelSheet = false }
    }
}

private struct SystemDiskUsageRow: Identifiable {
    let title: String
    let count: Int64?
    let sizeInBytes: Int64?
    let reclaimable: Int64?
    let symbol: String
    let color: Color
    var id: String { title }

    init(title: String, usage: CleanupResourceUsage, symbol: String, color: Color) {
        self.title = title
        self.count = usage.total
        self.sizeInBytes = usage.sizeInBytes
        self.reclaimable = usage.reclaimable
        self.symbol = symbol
        self.color = color
    }
}
