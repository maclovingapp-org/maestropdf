import AppKit
import MaclovingAbout
import MaclovingKit
import MaclovingOnboarding
import SwiftUI

@main
struct MaestroPDFApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let windows = AppWindows.shared
    @StateObject private var macloving = Macloving(appSlug: "maestropdf")

    var body: some Scene {
        // One document window per model; a tab can move to a window of its own and back
        // (Docs/MULTI-WINDOW.md). The UUID is the token of a window built for a moved tab.
        WindowGroup("Maestro PDF", id: "main", for: UUID.self) { $token in
            DocumentWindow(token: token) { model in
                model.applyTheme()
                DialogsServices.shared.start(model)
                appDelegate.flushPendingOpens()
            }
            .environmentObject(macloving)
            .maclovingOnboarding(pages: OnboardingContent.pages)
            .task { AboutOpener.action = { MaclovingAbout.show() } }
            .frame(minWidth: Metrics.windowMinSize.width, minHeight: Metrics.windowMinSize.height)
        }
        // Always open at launch, even when the last session ended with it closed. Unit tests run
        // without a window (they build their own models).
        .defaultLaunchBehavior(AppModel.isTesting ? .suppressed : .presented)
        // Files from Finder go to AppDelegate.application(_:open:) as tabs. Left to SwiftUI, an open
        // event replaced this window, and closing the last window quit the app.
        .handlesExternalEvents(matching: [])
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 1440, height: 920)
        .commands {
            MaclovingCommands(macloving: macloving)
            MaclovingOnboardingCommand(pages: OnboardingContent.pages)
            AppMenuCommands(windows: windows)
        }

        Window(String(localized: "Acknowledgements"), id: "acknowledgements") {
            AcknowledgementsView()
                .appStyle()
                .background(Palette.window)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 560, height: 560)
        // Opened from the Help menu only, never brought back at launch.
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        // A PDF opened from Finder goes to the main window; left out, SwiftUI opened this one too.
        .handlesExternalEvents(matching: [])

        Settings {
            // Settings change app-wide preferences, which every window's model shares.
            SettingsWindow()
                .environment(windows.primary)
                .environmentObject(macloving)
        }
        .windowResizability(.contentSize)
    }
}

/// One document window: claims its model (the one built for `token`, the first window's, or a
/// new one) and registers the window with `AppWindows`.
struct DocumentWindow: View {
    let token: UUID?
    let onFirstAppear: @MainActor (AppModel) -> Void
    @State private var model: AppModel?

    var body: some View {
        Group {
            if let model {
                MainWindow()
                    .environment(model)
                    .background { WindowHook(model: model) }
            } else {
                Color.clear
            }
        }
        .onAppear {
            guard model == nil else { return }
            let claimed = AppWindows.shared.claim(token)
            model = claimed
            onFirstAppear(claimed)
        }
    }
}

/// Tells `AppWindows` which `NSWindow` shows a model, once the view is in it.
struct WindowHook: NSViewRepresentable {
    let model: AppModel

    final class Probe: NSView {
        var model: AppModel?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, let model { AppWindows.shared.register(model, window: window) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.model = model
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) { nsView.model = model }
}

/// Files opened from Finder or the Dock before the first window exists are queued until it does.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The front window's model (the first window's while none is open).
    private var model: AppModel? { didFlush ? AppWindows.shared.frontModel : nil }
    private var pending: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        VisionOCR.register()  // Apple Vision reads text for Scan & OCR
        // The saved appearance applies before any window draws (C05, A06).
        switch ThemePreference(rawValue: AppModel.storage.string(forKey: "theme") ?? "") ?? .system {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// A recent file chosen in Spotlight (`SpotlightRecents`).
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let path = SpotlightRecents.path(from: userActivity), FileManager.default.fileExists(atPath: path) else { return false }
        self.application(application, open: [URL(fileURLWithPath: path)])
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let model else { pending.append(contentsOf: urls); return }
        urls.forEach { model.open(url: $0) }
        showMainWindow()
    }

    /// Files opened from Finder or the Dock while another window (Settings, an update prompt) is in
    /// front must still land in the visible main window.
    private func showMainWindow() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            MainWindowOpener.show()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AppModel.isTesting else { return }
        FinderServices.install()
        // File › Import from iPhone or iPad, once SwiftUI has built the menu bar.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            ContinuityCamera.install(AppWindows.shared.frontModel)
        }
        // A window shown during launch (an alert, an update prompt) can stop SwiftUI presenting the
        // main window; open it if it isn't up a moment after launch.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            if !NSApp.windows.contains(where: { $0.title == "Maestro PDF" && $0.isVisible }) { MainWindowOpener.show() }
        }
    }

    /// A Dock click brings the main window back, even while another window (Settings, an update
    /// prompt) is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowOpener.show()
        return false
    }

    private var didFlush = false

    func flushPendingOpens() {
        // Every window calls this as it appears; launch handling runs once.
        guard !didFlush else { return }
        didFlush = true
        let model = AppWindows.shared.frontModel
        pending.forEach { model.open(url: $0) }
        pending.removeAll()
        // DEBUG automation: `--open <path>` opens a file at launch (screenshots, tests).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--open"), args.indices.contains(i + 1) {
            model.open(url: URL(fileURLWithPath: args[i + 1]))
        }
        #if PERF_HARNESS
        PerfHarness.startIfRequested(model)
        #endif
        #if DEBUG
        // `--onboarding-snapshots <dir>` renders every onboarding page in light and dark for the
        // owner's review, then quits.
        if let i = args.firstIndex(of: "--onboarding-snapshots"), args.indices.contains(i + 1) {
            let directory = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                let written = (try? MaclovingOnboarding.writeSnapshots(to: directory, pages: OnboardingContent.pages)) ?? []
                print("onboarding snapshots: \(written.count) files in \(directory.path)")
                NSApp.terminate(nil)
            }
            return
        }
        // `--dialog-snapshots <dir>` (with `--dialog-snapshots-pdf <path>`, else the showcase)
        // renders every dialog in light and dark, then quits.
        if let i = args.firstIndex(of: "--dialog-snapshots"), args.indices.contains(i + 1) {
            let directory = URL(fileURLWithPath: args[i + 1])
            let pdf = args.firstIndex(of: "--dialog-snapshots-pdf").flatMap { args.indices.contains($0 + 1) ? URL(fileURLWithPath: args[$0 + 1]) : nil }
            Task { @MainActor in
                // Last session's documents finish opening first, so they don't take the active tab.
                try? await Task.sleep(for: .seconds(1.5))
                await DialogSnapshots.write(to: directory, pdf: pdf, model: model)
                NSApp.terminate(nil)
            }
            return
        }
        // `--page N` jumps to page N (1-based) once the document is open; `--panel name` opens a panel.
        if let i = args.firstIndex(of: "--page"), args.indices.contains(i + 1), let n = Int(args[i + 1]) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                model.activeTab?.go(to: n - 1)
            }
        }
        if let i = args.firstIndex(of: "--window-size"), args.indices.contains(i + 1) {
            let parts = args[i + 1].split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    if let window = NSApp.windows.first(where: { $0.isVisible && $0.title == "Maestro PDF" }) {
                        window.setContentSize(NSSize(width: parts[0], height: parts[1]))
                        window.center()
                    }
                }
            }
        }
        // `--tool <group>`, `--mode <all|edit|convert|sign|read>`, `--expand-all-tools`, `--combine`,
        // `--settings`, `--command <id>` set up a screen for screenshots.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if let i = args.firstIndex(of: "--mode"), args.indices.contains(i + 1), let mode = WorkspaceMode(rawValue: args[i + 1]) { model.switchMode(mode) }
            if let i = args.firstIndex(of: "--tool"), args.indices.contains(i + 1) { model.selectTool(args[i + 1]) }
            if args.contains("--expand-all-tools") { model.allToolsExpanded = true }
            if args.contains("--combine") { model.run("page.combine") }
            if args.contains("--settings") { model.run("app.preferences") }
            if let i = args.firstIndex(of: "--command"), args.indices.contains(i + 1) { model.run(args[i + 1]) }
        }
        if let i = args.firstIndex(of: "--panel"), args.indices.contains(i + 1), let panel = RightPanel(rawValue: args[i + 1]) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                model.rightPanel = panel
            }
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let windows = AppWindows.shared
        let models = windows.models(sharing: windows.frontModel)
        guard let model = models.first(where: { $0.tabs.contains(where: \.isDirty) }),
              let dirty = model.tabs.first(where: \.isDirty) else { return .terminateNow }
        windows.bringForward(model)
        model.activate(dirty.id)
        model.pendingClose = dirty.id
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !AppModel.isTesting }

    /// Right-click the Dock icon: recent files, then Merge PDFs… and Split PDF….
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockMenu.make(AppWindows.shared.frontModel)
    }
}

/// Closing a window with unsaved documents asks first, while the window is still open (W03).
/// Wraps a document window's delegate to stop a close while a tab has unsaved changes; every other
/// delegate message goes to SwiftUI's own delegate.
@MainActor
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    weak var model: AppModel?
    weak var original: NSWindowDelegate?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let model, let dirty = model.tabs.first(where: \.isDirty) {
            model.activate(dirty.id)
            model.pendingClose = dirty.id
            return false
        }
        return forwardee?.windowShouldClose?(sender) ?? true
    }

    /// SwiftUI's own delegate, never another guard (that would recurse forever).
    private var forwardee: NSWindowDelegate? {
        guard let original, !(original is WindowCloseGuard) else { return nil }
        return original
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (forwardee?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwardee?.responds(to: aSelector) == true ? forwardee : super.forwardingTarget(for: aSelector)
    }
}
