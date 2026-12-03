import AppKit
import ContainerDeskCore
import Darwin
import SwiftUI

@main
struct ContainerDeskApp: App {
    @State private var store = AppStore()
    @State private var mlxStore = MLXStore(service: DefaultMLXModelService(configuration: MLXConfiguration()))
    @State private var externalMLXStore = ExternalMLXStore()
    @AppStorage(AppAppearance.defaultsKey) private var appearanceRawValue = AppAppearance.system.rawValue
    @NSApplicationDelegateAdaptor(ContainerDeskAppDelegate.self) private var appDelegate

    private var preferredColorScheme: ColorScheme? {
        AppAppearance.storedValue(appearanceRawValue).preferredColorScheme
    }

    var body: some Scene {
        WindowGroup("ContainerDesk") {
            ContentView(store: store, mlxStore: mlxStore, externalMLXStore: externalMLXStore)
                .preferredColorScheme(preferredColorScheme)
                .onAppear {
                    appDelegate.mlxStore = mlxStore
                    appDelegate.store = store
                }
        }
        .defaultSize(width: 1280, height: 820)
        // Each page has its own header, so the toolbar title only repeated it and cost a row.
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            ContainerDeskCommands(store: store, mlxStore: mlxStore, externalMLXStore: externalMLXStore)
        }

        Settings {
            SettingsView(store: store, mlxStore: mlxStore)
                .preferredColorScheme(preferredColorScheme)
        }
    }
}

@MainActor
private final class ContainerDeskAppDelegate: NSObject, NSApplicationDelegate {
    var mlxStore: MLXStore?
    var store: AppStore?
    private var terminationInProgress = false
    private var terminationTask: Task<Void, Never>?
    private var terminationSignalSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Darwin.signal(SIGTERM, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signalSource.setEventHandler { [weak self] in self?.terminateForSignal() }
        signalSource.resume()
        terminationSignalSource = signalSource

        // A bare executable (`swift run`) has no bundle for LaunchServices to activate, so it
        // brings itself forward. A bundled app is activated by LaunchServices on a normal launch,
        // and forcing it here overrode `open -g`, login items and other background launches.
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Handles SIGTERM from scripts, `kill` and logout.
    private func terminateForSignal() {
        guard NSApp.windows.contains(where: { $0.attachedSheet != nil }) else {
            // Terminate from a run-loop callout, not from inside this main-queue block.
            // `applicationShouldTerminate` replies later from a main-actor task, and a
            // terminate call nested in a main-queue block holds that queue, so quit hung.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            return
        }
        // AppKit ignores `terminate:` while a window has a sheet attached, and SwiftUI keeps its
        // sheets attached until their own state changes, so a signal sent with any form open
        // was dropped. Run the same guarded shutdown directly, then exit. Open forms hold no
        // committed work; limits recovery can still decline the quit exactly as before.
        guard !terminationInProgress else { return }
        terminationInProgress = true
        terminationTask = Task { @MainActor in
            if await shutdownForTermination(alertWindow: NSApp.windows.first(where: { $0.canBecomeMain })) {
                exit(0)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationInProgress else { return .terminateLater }
        terminationInProgress = true
        terminationTask = Task { @MainActor in
            let ready = await shutdownForTermination(alertWindow: sender.windows.first(where: { $0.canBecomeMain }))
            sender.reply(toApplicationShouldTerminate: ready)
        }
        return .terminateLater
    }

    /// Returns false, leaving the app running, when limits recovery must keep it open.
    private func shutdownForTermination(alertWindow: NSWindow?) async -> Bool {
        // Allow a disk replacement to finish its recovery transaction before
        // shutting down its helpers. If it stalls, decline Quit instead of
        // interrupting recovery or holding system logout indefinitely.
        let progress = store?.limitsOperationContainerID == nil ? nil : recoveryQuitProgress()
        let result = await LimitsQuitWaiter.wait { store?.limitsOperationContainerID != nil }
        progress?.close()
        guard result == .ready else {
            terminationInProgress = false
            terminationTask = nil
            if result == .timedOut {
                let alert = NSAlert()
                alert.messageText = "Container recovery is still running"
                alert.informativeText = "ContainerDesk stayed open after waiting 30 seconds so the container disk can finish recovering. You can keep using the app and quit again when recovery finishes."
                alert.addButton(withTitle: "Keep App Open")
                if let alertWindow { alert.beginSheetModal(for: alertWindow, completionHandler: { _ in }) }
                else { alert.runModal() }
            }
            return false
        }
        ProcessExecutableClient.beginApplicationShutdown()
        await store?.shutdown()
        await ContainerTerminalSession.shutdownAll()
        await mlxStore?.shutdown()
        await ProcessExecutableClient.shutdownAll()
        return true
    }

    private func recoveryQuitProgress() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 190), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Finishing container recovery"
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) {
            ProgressView("Waiting for container recovery…")
            Text("The app will wait up to 30 seconds before staying open to protect the container disk. Recovery continues if you keep the app open.").font(.callout)
            HStack { Spacer(); Button("Keep App Open") { self.terminationTask?.cancel() } }
        }.padding(24))
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        return panel
    }
}
