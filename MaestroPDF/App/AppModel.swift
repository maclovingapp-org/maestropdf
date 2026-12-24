import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// A recently opened file (upstream `RecentFile`).
struct RecentFile: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var path: String
    var pages: Int
    var size: UInt64
    var id: String { path }
}

/// A short message at the bottom of the window (upstream toast), with an optional title and
/// icon (a script's `app.alert` gives both).
struct Toast: Identifiable, Equatable {
    enum Kind: Equatable {
        case plain, status, warning, error, question

        /// The SF Symbol shown before the text; none for a plain notice.
        var symbol: String? {
            switch self {
            case .plain: nil
            case .status: "info.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            case .question: "questionmark.circle.fill"
            }
        }

        /// A notice reporting a failure reads as a warning; anything else stays plain.
        static func inferred(from message: String) -> Kind {
            let m = message.lowercased()
            let starts = ["couldn’t", "couldn't", "can’t", "can't", "cannot", "unable"]
            if starts.contains(where: { m.hasPrefix($0) }) || m.contains(" failed") || m.hasSuffix("failed") { return .warning }
            return .plain
        }
    }

    /// A button on a toast (Show in Finder, Open…). A toast with actions stays up longer.
    struct Action: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let perform: @MainActor () -> Void
        static func == (a: Action, b: Action) -> Bool { a.id == b.id }
    }

    let id = UUID()
    let message: String
    var title: String? = nil
    var kind: Kind = .plain
    var actions: [Action] = []
}

/// The app's state: open documents, the workspace layout and the command dispatcher.
@MainActor
@Observable
final class AppModel {
    /// Where the model keeps its settings and lists. Unit tests get a throwaway suite, so the files
    /// they open never reach the real Recent list or session memory.
    nonisolated static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    nonisolated(unsafe) static let storage: UserDefaults = {
        guard isTesting,
              let suite = UserDefaults(suiteName: "com.macloving.maestropdf.tests") else { return .standard }
        suite.removePersistentDomain(forName: "com.macloving.maestropdf.tests")
        return suite
    }()

    /// Application Support, or a throwaway folder in unit tests, so they never touch the real
    /// recovery files, dictionaries or digital IDs.
    nonisolated static let applicationSupport: URL = {
        let files = FileManager.default
        if isTesting {
            return files.temporaryDirectory.appendingPathComponent("maestro-tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? files.temporaryDirectory
    }()

    /// The clipboard; unit tests use one of their own.
    static let pasteboard: NSPasteboard = isTesting ? NSPasteboard(name: NSPasteboard.Name("com.macloving.maestropdf.tests")) : .general

    /// What every window shares (engine, preferences, recent lists); see `Docs/MULTI-WINDOW.md`.
    @ObservationIgnored let library: AppLibrary
    /// The one engine every window's documents live in (`library.engine`).
    @ObservationIgnored let engine: Engine
    /// The window showing this model (set by `WindowHook`); nil in tests.
    @ObservationIgnored weak var window: NSWindow?
    /// Home's own state for this window: pinned folder listings, the Merge PDFs list, Create.
    @ObservationIgnored let home = HomeStore()
    @ObservationIgnored let toolGroups: [ToolGroupInfo] = MaestroPDF.toolGroups()
    @ObservationIgnored let toolCategories: [ToolCategoryInfo] = MaestroPDF.toolCategories()
    @ObservationIgnored let commands: [CommandInfo] = MaestroPDF.commands()
    @ObservationIgnored let router = CommandRouter()
    /// Called after a tab closes, with its id, so areas can drop per-document state.
    @ObservationIgnored var closeHooks: [@MainActor (UInt64) -> Void] = []
    /// Called after undo, redo or revert changed a document (areas clear selections and editors).
    @ObservationIgnored var historyHooks: [@MainActor (DocumentTab) -> Void] = []

    // Documents
    var tabs: [DocumentTab] = []
    /// The active tab; `nil` shows Home.
    var activeTabID: UInt64?
    var closedTabs: [URL] {
        get { library.closedTabs }
        set { library.closedTabs = newValue }
    }
    /// The Combine files tab is focused (shown in the centre).
    var showingCombine = false { didSet { if showingCombine { combineOpen = true } } }
    /// The Combine files tab exists in the strip (it stays when another tab is focused).
    var combineOpen = false

    // Workspace
    var mode: WorkspaceMode = .allTools
    var leftOpen = true
    var leftPanel: LeftPanel = .allTools
    var allToolsExpanded = false
    var rightPanel: RightPanel?
    var lastRightPanel: RightPanel = .comments
    var rightBeforeRead: RightPanel?
    var quickTool: QuickTool = .select
    var toolsPaneWidth: CGFloat = Metrics.toolsPaneWidth
    var inspectorWidth: CGFloat = Metrics.inspectorWidth

    // UI state
    var enabledCommands: Set<String> = []
    var toasts: [Toast] = []
    var errorMessage: String?
    var showingCommandSearch = false { didSet { if showingCommandSearch && !oldValue { focusBeforeSearch = NSApp.keyWindow?.firstResponder } } }
    /// Bumped to move keyboard focus to the rail's page field (View › Go to Page).
    var focusPageField = 0
    /// Where focus was before ⌘K opened, restored when it closes (K02).
    @ObservationIgnored weak var focusBeforeSearch: NSResponder?
    var commandSearchText = ""
    var passwordPrompt: PasswordPrompt?
    /// Two or more PDFs dropped or chosen at once, waiting for Merge or Open Each.
    var mergeOffer: [URL] = []
    /// Toasts kept up while the pointer is on them or a button in them has focus.
    @ObservationIgnored var heldToasts: Set<UUID> = []
    /// A tab dropped on another tab, waiting for Merge or Move.
    var tabDropOffer: TabDropOffer?
    /// The tools opened last, newest first.
    var recentTools: [String] {
        get { library.recentTools }
        set { library.recentTools = newValue }
    }
    @ObservationIgnored private var rememberTask: Task<Void, Never>?
    /// The file Quick Look is showing (Home's Recent list), nil when closed.
    var quickLookURL: URL?
    /// The Recent row under the pointer, for Space to Quick Look it.
    @ObservationIgnored var hoveredRecent: URL?
    /// Open files and pages remembered between launches.
    var memory: SessionMemory {
        get { library.memory }
        set { library.memory = newValue }
    }
    /// The files open when the app last quit (those still on disk), offered on Home until reopened
    /// or dismissed.
    var lastSession: [URL] {
        get { library.lastSession }
        set { library.lastSession = newValue }
    }
    var pendingClose: UInt64?
    /// A workspace key that replaces the page canvas while set (for example OCR text correction).
    var workspaceOverride: String?
    /// The dialog a command asked for; feature areas present it (see `DialogHost`).
    var activeDialog: String?

    // Preferences (persisted)
    var theme: ThemePreference {
        get { library.theme }
        set { library.theme = newValue; applyTheme() }
    }
    var recentFiles: [RecentFile] {
        get { library.recentFiles }
        set { library.recentFiles = newValue }
    }
    var recentLimit: Int {
        get { library.recentLimit }
        set { library.recentLimit = newValue }
    }
    var pinnedTools: [String] {
        get { library.pinnedTools }
        set { library.pinnedTools = newValue }
    }
    var pinnedFolders: [String] {
        get { library.pinnedFolders }
        set { library.pinnedFolders = newValue }
    }

    struct PasswordPrompt: Identifiable {
        let id = UUID()
        let url: URL
        var wrong = false
    }

    /// A window's model. The app's windows share `AppLibrary.shared`; a model built without one
    /// (unit tests) gets its own library, so tests don't see each other's documents and lists.
    init(library: AppLibrary? = nil) {
        self.library = library ?? AppLibrary()
        engine = self.library.engine
        CommandRouter.registerAll(router)
        refreshCommands()
        closeHooks.append { FormsStore.shared.forget($0) }
        Suggestions.register()
        closeHooks.append { Suggestions.shared.forget($0) }
    }

    // MARK: Active document

    var activeTab: DocumentTab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    var hasDocument: Bool { activeTab != nil }

    func tab(_ id: UInt64) -> DocumentTab? { tabs.first { $0.id == id } }

    func group(_ id: String) -> ToolGroupInfo? { toolGroups.first { $0.id == id } }

    func command(_ id: String) -> CommandInfo? { commands.first { $0.id == id } }

    func isEnabled(_ command: String) -> Bool { enabledCommands.contains(command) }

    func refreshCommands() {
        let doc = activeTabID
        enabledCommands = Set((try? engine.enabledCommands(document: doc)) ?? [])
    }

    func cycleTab(by step: Int) {
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == activeTabID } ?? -1
        let next = (index + step + tabs.count) % tabs.count
        activate(tabs[next].id)
    }

    func activate(_ id: UInt64?) {
        activeTabID = id
        showingCombine = false
        if id == nil, mode == .read { exitRead() }
        refreshCommands()
    }

    // MARK: Opening

    func openDialog() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .image, .plainText]
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "Open a PDF")
        guard panel.runModal() == .OK else { return }
        openOrOfferMerge(panel.urls)
    }

    /// Open `urls`, but when they are two or more PDFs (and nothing else), ask first whether to
    /// merge them into one PDF or open each (Open dialog and drops).
    func openOrOfferMerge(_ urls: [URL]) {
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        if pdfs.count >= 2 && pdfs.count == urls.count && !combineShowing {
            mergeOffer = pdfs
        } else {
            urls.forEach { open(url: $0) }
        }
    }

    /// Choose one PDF, open it (or switch to its tab), then run `action` on it. Home's quick
    /// actions use this: Split, Compress and Sign start from a file, not a tool panel.
    func openThen(message: String, prompt: String, _ action: @escaping @MainActor (AppModel) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.message = message
        panel.prompt = prompt
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url: url, then: action)
    }

    // MARK: Session memory

    /// Home › Reopen: open the files from last time, in their old order.
    func reopenLastSession() {
        let urls = lastSession
        lastSession = []
        urls.forEach { open(url: $0) }
    }

    /// Record the open files and their pages (the window calls this as they change). While Home
    /// still offers last time's files and nothing is open, the old list is kept.
    func rememberSession() {
        // Every window's files, this one's first when it isn't registered (tests).
        let windows = AppWindows.shared.models(sharing: self)
        let open = windows.flatMap { model in
            model.tabs.compactMap { tab -> SessionMemory.FileView? in
                guard let url = tab.url else { return nil }
                // The side panel belongs to the window; it is remembered for the file in front.
                let panel = tab.id == model.activeTabID ? (model.rightPanel?.rawValue ?? SessionMemory.noPanel) : nil
                return SessionMemory.FileView(path: url.path, page: tab.currentPage, zoom: tab.zoom, fit: tab.fit.rawValue,
                                              layout: tab.layout.rawValue, panel: panel)
            }
        }
        memory.remember(open)
        if open.isEmpty && !lastSession.isEmpty { return }
        memory.save(files: open.map(\.path))
    }

    /// `rememberSession` a moment after the last change (zooming changes it many times a second).
    func rememberSessionSoon() {
        rememberTask?.cancel()
        rememberTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.rememberSession()
        }
    }

    /// Put `tab` back the way its file was left: page, zoom, layout and side panel.
    func restoreView(_ tab: DocumentTab, path: String, includingPage: Bool) {
        guard let view = memory.view(for: path) else { return }
        if let layout = view.layout.flatMap(PageLayout.init(rawValue:)) { tab.layout = layout }
        if let fit = view.fit.flatMap(ZoomFit.init(rawValue:)) {
            tab.fit = fit
            if fit == .none, let zoom = view.zoom, zoom > 0 { tab.zoom = zoom }
        }
        if let panel = view.panel {
            rightPanel = RightPanel(rawValue: panel)
            if let open = rightPanel { lastRightPanel = open }
        }
        if includingPage, view.page > 0, view.page < tab.pageCount { tab.go(to: view.page, recordHistory: false) }
    }

    /// The password prompt for `url` was cancelled: drop what was waiting for it.
    func forgetAfterOpen(_ url: URL) { afterOpen[url.standardizedFileURL.path] = nil }

    /// Open `url`, then run `action` once its tab is showing.
    func open(url: URL, then action: @escaping @MainActor (AppModel) -> Void) {
        if let owner = AppWindows.shared.owner(ofFile: url, besides: self), let existing = owner.tabs.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) {
            owner.activate(existing.id)
            AppWindows.shared.bringForward(owner)
            action(owner)
            return
        }
        if let existing = tabs.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) {
            activate(existing.id)
            action(self)
            return
        }
        afterOpen[url.standardizedFileURL.path] = action
        open(url: url)
    }

    func open(url: URL, password: String? = nil) {
        if let existing = tabs.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) {
            activate(existing.id)
            return
        }
        // Already open in another window: bring that window and tab forward.
        if let owner = AppWindows.shared.owner(ofFile: url, besides: self), let existing = owner.tabs.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) {
            owner.activate(existing.id)
            AppWindows.shared.bringForward(owner)
            return
        }
        // A second request for a file still loading (Finder and a launch argument at once) waits for
        // the first instead of opening it twice.
        let key = url.standardizedFileURL.path
        guard !opening.contains(key) else { return }
        opening.insert(key)
        let engine = engine
        let path = url.path
        Task {
            defer { opening.remove(key) }
            let result = await Task.detached { () -> Result<DocumentSummary, Error> in
                do {
                    // Images and text files become a new PDF, as in upstream (open_converted).
                    if url.pathExtension.lowercased() != "pdf", let handle = FileHandle(forReadingAtPath: path) {
                        let head = (try? handle.read(upToCount: 16)) ?? Data()
                        try? handle.close()
                        if isConvertible(name: url.lastPathComponent, head: head), !head.starts(with: Data("%PDF".utf8)) {
                            let bytes = try Data(contentsOf: url)
                            return .success(try engine.openConverted(name: url.lastPathComponent, bytes: bytes))
                        }
                    }
                    return .success(try engine.openFile(path: path, password: password))
                } catch { return .failure(error) }
            }.value
            switch result {
            case .success(let summary):
                let tab = DocumentTab(summary: summary, url: url, engine: engine)
                tabs.append(tab)
                activate(tab.id)
                if mode == .allTools, allToolsExpanded { allToolsExpanded = false }
                if password != nil { Suggestions.shared.unlockedWithPassword.insert(tab.id) }
                // Continue where the file was left: its page (unless a quick action is about to take
                // over), zoom, layout and side panel.
                restoreView(tab, path: url.path, includingPage: afterOpen[key] == nil)
                addRecent(summary, url: url)
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                afterOpen.removeValue(forKey: key)?(self)
            case .failure(BridgeError.PasswordRequired):
                passwordPrompt = PasswordPrompt(url: url)
            case .failure(BridgeError.WrongPassword):
                passwordPrompt = PasswordPrompt(url: url, wrong: true)
            case .failure(let error):
                afterOpen[key] = nil
                errorMessage = String(localized: "“\(url.lastPathComponent)” couldn’t be opened. \(error.userMessage)")
            }
        }
    }

    /// Toast buttons for a file just written: Show in Finder, and Open for a PDF.
    func fileActions(_ url: URL) -> [Toast.Action] {
        var actions = [Toast.Action(title: String(localized: "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }]
        if url.pathExtension.lowercased() == "pdf" {
            actions.append(Toast.Action(title: String(localized: "Open")) { [weak self] in self?.open(url: url) })
        }
        return actions
    }

    /// Files being opened right now (standardized paths).
    @ObservationIgnored private var opening: Set<String> = []
    /// What to do once a file being opened is showing (keyed like `opening`). A password prompt
    /// keeps it waiting; a failure drops it.
    @ObservationIgnored private var afterOpen: [String: @MainActor (AppModel) -> Void] = [:]

    /// Open PDF bytes that have no file yet (combined, created or extracted documents).
    func openNew(name: String, bytes: Data) {
        do {
            adopt(try engine.openBytes(name: name, bytes: bytes))
        } catch {
            errorMessage = error.userMessage
        }
    }

    /// A document the engine already opened (no file yet), in a new tab.
    func adopt(_ summary: DocumentSummary) {
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        tabs.append(tab)
        activate(tab.id)
    }

    // MARK: Closing

    func requestClose(_ id: UInt64) {
        guard let tab = tab(id) else { return }
        if tab.isDirty { pendingClose = id } else { close(id) }
    }

    func close(_ id: UInt64) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        if let url = tab.url { closedTabs.append(url) }
        try? engine.close(document: id)
        closeHooks.forEach { $0(id) }
        router.tabCloseHandlers.forEach { $0(id) }
        if activeTabID == id {
            activate(tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id)
        } else {
            refreshCommands()
        }
    }

    func reopenClosedTab() {
        guard let url = closedTabs.popLast() else { return }
        open(url: url)
    }

    // MARK: Saving

    @discardableResult
    func save(_ tab: DocumentTab, as url: URL? = nil) -> Bool {
        guard let target = url ?? tab.url else { return saveAs(tab) }
        do {
            let changes = tab.changesSinceSave
            let summary = try engine.save(document: tab.id, path: target.path)
            DocumentVersions.record(target)
            tab.url = target
            tab.update(summary, pixelsChanged: false)
            tab.lastEditAt = .distantPast
            addRecent(summary, url: target)
            refreshCommands()
            if let saved = Self.saveSummary(changes) {
                toast(saved, title: String(localized: "Saved \(target.lastPathComponent)"), kind: .status)
            }
            return true
        } catch {
            errorMessage = error.userMessage
            return false
        }
    }

    /// "Rotate pages ×2, Add comment": the edits a save wrote, in order, repeats counted. Nil
    /// when nothing was recorded (a plain save of an unchanged or new file).
    static func saveSummary(_ changes: [String]) -> String? {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for change in changes where !change.isEmpty {
            if counts[change] == nil { order.append(change) }
            counts[change, default: 0] += 1
        }
        guard !order.isEmpty else { return nil }
        var shown = order.prefix(4).map { counts[$0, default: 1] > 1 ? String(localized: "\($0) ×\(counts[$0, default: 1])") : $0 }
        if order.count > 4 { shown.append(String(localized: "\(order.count - 4) more")) }
        return shown.formatted(.list(type: .and))
    }

    @discardableResult
    func saveAs(_ tab: DocumentTab) -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = tab.url?.lastPathComponent ?? tab.title
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return save(tab, as: url)
    }

    /// Apply a changed summary from an edit to the active tab and refresh what depends on it.
    func applyEdit(_ tab: DocumentTab, _ result: () throws -> DocumentSummary) {
        do {
            tab.update(try result())
            refreshCommands()
        } catch {
            errorMessage = error.userMessage
        }
    }

    // MARK: Modes and panels

    func switchMode(_ new: WorkspaceMode) {
        if mode == .read, new != .read { exitRead() }
        mode = new
        allToolsExpanded = false
        if new != .read {
            leftPanel = new.leftPanel
            leftOpen = true
        }
        switch new {
        case .edit: quickTool = .editText
        case .read: enterRead()
        default: if quickTool == .editText { quickTool = .select }
        }
    }

    private func enterRead() {
        rightBeforeRead = rightPanel
        quickTool = .select
    }

    private func exitRead() {
        mode = .allTools
        rightPanel = rightBeforeRead
        rightBeforeRead = nil
    }

    func selectTool(_ groupID: String) {
        noteToolUsed(groupID)
        allToolsExpanded = false
        leftOpen = true
        leftPanel = groupID == "organize" ? .organize : .tool(groupID)
    }

    /// The tools opened last, newest first (⌘K lists them before the rest).
    static let recentToolCount = 3

    func noteToolUsed(_ groupID: String) {
        guard group(groupID) != nil else { return }
        recentTools.removeAll { $0 == groupID }
        recentTools.insert(groupID, at: 0)
        recentTools = Array(recentTools.prefix(Self.recentToolCount))
        AppModel.storage.set(recentTools, forKey: "recentTools")
    }

    func toggleRightPanel(_ panel: RightPanel) {
        if rightPanel == panel {
            rightPanel = nil
        } else {
            rightPanel = panel
            lastRightPanel = panel
        }
    }

    func togglePin(_ groupID: String) {
        if let index = pinnedTools.firstIndex(of: groupID) {
            pinnedTools.remove(at: index)
            let label = group(groupID)?.label ?? groupID
            toast(String(localized: "Unpinned \(label) from Home"))
        } else {
            pinnedTools.append(groupID)
        }
    }

    // MARK: Commands

    /// Run a registry command by id (menus, ⌘K, tool panels, shortcuts).
    func run(_ id: String) {
        guard router.run(id, in: self) else {
            toast(String(localized: "“\(command(id)?.label ?? id)” isn’t available yet."))
            return
        }
    }

    func toast(_ message: String, title: String? = nil, kind: Toast.Kind? = nil, actions: [Toast.Action] = []) {
        let title = title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let kind = kind ?? Toast.Kind.inferred(from: message)
        var actions = actions
        // A toast right after an edit (rotate, delete pages, apply redactions…) offers to undo it.
        if actions.isEmpty, kind != .warning, kind != .error, let tab = activeTab,
           Date().timeIntervalSince(tab.lastEditAt) < 1, tab.summary.undoLabel != nil {
            let id = tab.id
            actions = [Toast.Action(title: String(localized: "Undo")) { [weak self] in
                guard let self else { return }
                if activeTabID != id { activate(id) }
                run("app.undo")
            }]
        }
        let toast = Toast(message: message, title: title, kind: kind, actions: actions)
        toasts.append(toast)
        let spoken = title.map { "\($0). \(message)" } ?? message
        let offered = actions.map(\.title).formatted(.list(type: .or))
        AccessibilityNotification.Announcement(actions.isEmpty ? spoken : String(localized: "\(spoken). \(offered) available.")).post()
        Task {
            try? await Task.sleep(for: .seconds(actions.isEmpty ? 3.5 : 8))
            // A toast with buttons stays while the pointer is on it or one of its buttons has focus.
            while heldToasts.contains(toast.id) { try? await Task.sleep(for: .milliseconds(500)) }
            toasts.removeAll { $0.id == toast.id }
        }
    }

    /// Keep a toast up (pointer over it, or keyboard focus on one of its buttons) or let it go.
    func holdToast(_ id: UUID, _ held: Bool) {
        if held { heldToasts.insert(id) } else { heldToasts.remove(id) }
    }

    // MARK: Recent files

    private func addRecent(_ summary: DocumentSummary, url: URL) {
        recentFiles.removeAll { $0.path == url.path }
        recentFiles.insert(RecentFile(name: url.lastPathComponent, path: url.path, pages: summary.pages.count, size: summary.fileSize), at: 0)
        recentFiles = Array(recentFiles.prefix(max(recentLimit, 0)))
        persistRecent()
    }

    func removeRecent(_ file: RecentFile) {
        recentFiles.removeAll { $0.id == file.id }
        persistRecent()
    }

    func clearRecent() {
        recentFiles.removeAll()
        persistRecent()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    func persistRecent() {
        if let data = try? JSONEncoder().encode(recentFiles) { AppModel.storage.set(data, forKey: "recentFiles") }
        SpotlightRecents.update(recentFiles)
    }

    // MARK: Appearance

    func applyTheme() {
        switch library.theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Show an error from the engine or the system in plain words.
    func show(_ error: Error) { errorMessage = error.userMessage }
}
