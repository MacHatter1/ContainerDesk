import AppKit
import ContainerDeskCore
import SwiftUI
import Testing
@testable import ContainerDeskApp

/// Opt-in visual check. Renders each page of the main window into PNG files from the test
/// process, using the real (read-only) runtime inventory. No window is ever ordered on screen,
/// so nothing takes focus. Run with:
///
///     CONTAINERDESK_SNAPSHOT_DIR=/tmp/shots swift test --filter UISnapshotTests
///
/// Optional: CONTAINERDESK_SNAPSHOT_PAGES=containers,images and
/// CONTAINERDESK_SNAPSHOT_APPEARANCE=light,dark (default light,dark), and
/// CONTAINERDESK_SNAPSHOT_WAIT=seconds to let each page load (default 3), and
/// CONTAINERDESK_SNAPSHOT_SELECT=<row> to also render each table page with that row selected
/// (0 is the first), CONTAINERDESK_SNAPSHOT_TABS=Logs,Stats to render those detail tabs, and
/// CONTAINERDESK_SNAPSHOT_SIZE=1000x680 to change the window size (default 1280x820), and
/// CONTAINERDESK_SNAPSHOT_RESIZE=1000x680 to resize the window after the page loads, and
/// CONTAINERDESK_SNAPSHOT_SHEETS=1 to render each resource page's forms (never submitted).
@Suite(.serialized)
struct UISnapshotTests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let directory = environment["CONTAINERDESK_SNAPSHOT_DIR"] ?? ""

    @MainActor @Test(.enabled(if: !directory.isEmpty))
    func renderEveryPage() async throws {
        _ = NativeTestApplication.shared
        let output = URL(fileURLWithPath: Self.directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "UISnapshot.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(defaults: defaults)
        let mlxStore = MLXStore(service: DefaultMLXModelService(configuration: MLXConfiguration()), defaults: defaults)
        let externalMLXStore = ExternalMLXStore()
        let pages = Self.environment["CONTAINERDESK_SNAPSHOT_PAGES"]?.split(separator: ",").map(String.init)
        let appearances = (Self.environment["CONTAINERDESK_SNAPSHOT_APPEARANCE"] ?? "light,dark").split(separator: ",").map(String.init)
        let wait = Double(Self.environment["CONTAINERDESK_SNAPSHOT_WAIT"] ?? "") ?? 3
        let size = (Self.environment["CONTAINERDESK_SNAPSHOT_SIZE"] ?? "1280x820").split(separator: "x").compactMap { Double($0) }
        let selectedRow = Int(Self.environment["CONTAINERDESK_SNAPSHOT_SELECT"] ?? "")
        // Each page gets a fresh window: outside a real scene, @SceneStorage keeps no writes,
        // so the sidebar cannot switch pages, but a new ContentView can start on any page.
        for section in ContainerSection.allCases where pages?.contains(section.rawValue) ?? true {
            let resourceStates = ResourceFeatureStateCache()
            let host = NSHostingView(rootView: ContentView(store: store, mlxStore: mlxStore, externalMLXStore: externalMLXStore,
                                                           initialSection: section, resourceStates: resourceStates))
            host.sceneBridgingOptions = [.toolbars]
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.first ?? 1_280, height: size.last ?? 820),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titleVisibility = .hidden
            window.toolbarStyle = .unifiedCompact
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .seconds(wait))
            // Optionally resize after loading, the way a person drags a window smaller.
            let resize = (Self.environment["CONTAINERDESK_SNAPSHOT_RESIZE"] ?? "").split(separator: "x").compactMap { Double($0) }
            if resize.count == 2 {
                window.setContentSize(NSSize(width: resize[0], height: resize[1]))
                try await Task.sleep(for: .seconds(1))
            }
            try await capture(window, as: section.rawValue, appearances: appearances, in: output)
            // Optionally select the first row of the page's table to render its detail pane.
            // Optionally render the page's forms. Sheets cannot attach to a window that is never
            // on screen, so each form is hosted in its own offscreen window. Nothing is submitted.
            if Self.environment["CONTAINERDESK_SNAPSHOT_SHEETS"] == "1" {
                for (name, view) in sheets(for: section, store: store) {
                    let sheetHost = NSHostingView(rootView: view)
                    sheetHost.sceneBridgingOptions = [.toolbars, .title]
                    let size = sheetHost.fittingSize
                    let sheetWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: max(size.width, 360), height: min(max(size.height, 200), 760)),
                                               styleMask: [.titled], backing: .buffered, defer: false)
                    sheetWindow.isReleasedWhenClosed = false
                    sheetWindow.contentView = sheetHost
                    try await Task.sleep(for: .seconds(2))
                    try await capture(sheetWindow, as: "\(section.rawValue)-sheet-\(name)", appearances: appearances, in: output)
                    sheetWindow.contentView = nil
                    sheetWindow.close()
                }
            }
            if let selectedRow,
               let table = Self.descendants(of: host).compactMap({ $0 as? NSTableView }).first(where: { !($0.dataSource is ContainerSidebarList.Coordinator) && $0.numberOfRows > selectedRow }) {
                table.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
                try await Task.sleep(for: .seconds(wait))
                try await capture(window, as: "\(section.rawValue)-row\(selectedRow)", appearances: appearances, in: output)
                // Detail tabs are listed explicitly so a run never opens Terminal, which
                // would start a shell in the container.
                let tabs = (Self.environment["CONTAINERDESK_SNAPSHOT_TABS"] ?? "").split(separator: ",").compactMap { ResourceDetailTab(rawValue: String($0)) }
                if [.containers, .images, .volumes, .networks, .registries, .machines].contains(section) {
                    for tab in tabs where tab != .terminal {
                        resourceStates.state(for: section).detailTab = tab
                        try await Task.sleep(for: .seconds(wait))
                        try await capture(window, as: "\(section.rawValue)-row\(selectedRow)-\(tab.rawValue.lowercased())", appearances: appearances, in: output)
                    }
                }
            }
        }
    }

    @MainActor private func sheets(for section: ContainerSection, store: AppStore) -> [(String, AnyView)] {
        switch section {
        case .containers:
            var views: [(String, AnyView)] = [
                ("run", AnyView(ContainerRunSheet(store: store) { _ in })),
                ("profiles", AnyView(EnvironmentProfilesSheet(store: store))),
            ]
            if let running = store.snapshots[.containers]?.items.first(where: { ($0.state ?? "").contains("running") }) {
                views.append(("limits", AnyView(EditContainerLimitsSheet(container: running, store: store))))
            }
            if let connection = store.dockerContainers.inventory?.connection {
                views.append(("docker-run", AnyView(DockerRunSheet(app: store, connection: connection) { _ in })))
            }
            return views
        case .images, .volumes, .networks, .registries:
            return [("create", AnyView(ResourceFormSheet(section: section, store: store) { _ in }))]
        default:
            return []
        }
    }

    @MainActor private func capture(_ window: NSWindow, as name: String, appearances: [String], in output: URL) async throws {
        for appearance in appearances {
            window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(400))
            let png = try #require(Self.render(window))
            try png.write(to: output.appendingPathComponent("\(name)-\(appearance).png"))
        }
    }

    @MainActor private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }

    @MainActor private static func render(_ window: NSWindow) -> Data? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

}
