import AppKit
import Foundation
import Observation

/// Background work behind the Dialogs area's settings: applying preferences to the engine and to
/// new views, watching open files for changes on disk, autosaving for crash recovery, and
/// remembering the last session and each document's last view (upstream `persist/*`,
/// `platform/file_watch.rs`).
///
/// `start(_:)` runs once, when the main window appears (`MaestroPDFApp`), before any file opens.
/// `startSoon(_:)` in this area's views and commands is a no-op after that; it only matters when a
/// view is shown without the app (tests, previews).
@MainActor
final class DialogsServices {
    static let shared: DialogsServices = {
        #if DEBUG
        // Screenshot automation: `--recovery-dir <path>` reads and writes recovery files there.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--recovery-dir"), args.indices.contains(i + 1) {
            return DialogsServices(recovery: RecoveryStore(directory: URL(fileURLWithPath: args[i + 1])))
        }
        #endif
        return DialogsServices()
    }()

    private weak var model: AppModel?
    private var timer: Timer?
    private var known: Set<UInt64> = []
    private var stamps: [UInt64: FileStamp] = [:]
    /// Documents whose file changed on disk while they had unsaved changes (notice 10).
    private(set) var diskChanged: Set<UInt64> = []
    private var dismissedDisk: Set<UInt64> = []
    private var ticks = 0
    private var appliedReading: [UInt64: ReadingColorsInfo?] = [:]
    let recovery: RecoveryStore
    /// Recovery files left by a session that didn't shut down normally (shown in "Recover").
    var leftovers: [RecoveryStore.Entry] = []

    struct FileStamp: Equatable {
        let size: UInt64
        let modified: Date
    }

    var isStarted: Bool { model != nil }

    /// The open tabs of every window (they share one engine), not only the first window's.
    private func tabs(_ model: AppModel) -> [DocumentTab] { AppWindows.shared.allTabs(sharing: model) }

    /// The window holding `tab`.
    private func owner(_ tab: DocumentTab, _ model: AppModel) -> AppModel {
        AppWindows.shared.owner(ofTab: tab.id, sharing: model) ?? model
    }

    init(recovery: RecoveryStore = RecoveryStore()) {
        self.recovery = recovery
    }

    /// Use `model` without starting the timers, observers or launch work (tests).
    func attach(_ model: AppModel) {
        self.model = model
    }
    private var starting = false

    /// Start after the current view update (safe to call from a view body).
    func startSoon(_ model: AppModel) {
        guard self.model == nil, !starting else { return }
        starting = true
        Task { @MainActor in self.start(model) }
    }

    func start(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        applyEnginePreferences()
        recovery.claim()
        leftovers = recovery.leftovers()
        if !leftovers.isEmpty, model.activeDialog == nil {
            model.activeDialog = "recovery"
        }
        // Last session's files come back first; files opened from Finder or the command line open
        // after them, in front (upstream `reopen_last_files`, #442). Documents the Recovery dialog
        // offers are skipped so nothing opens twice.
        restoreLastSession(skipping: Set(leftovers.compactMap(\.meta.path)))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = 0.2  // lets macOS group the wake-ups
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
        observeTabs()
        tick()
        #if DEBUG
        debugLaunchArguments(model)
        #endif
    }

    #if DEBUG
    /// Screenshot automation: `--dialog <key>` (with `--properties-tab <tab>`) and `--settings`.
    private func debugLaunchArguments(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        if let tab = value("--properties-tab").flatMap(PropertiesTab.init(rawValue:)) { PropertiesTab.requested = tab }
        if let key = value("--dialog") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                model.activeDialog = key
            }
        }
        if args.contains("--settings") { SettingsOpener.open() }
        // `--auto-recover`: the Recovery sheet's Recover, clicked (password prompts follow).
        if args.contains("--auto-recover") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                let chosen = self.leftovers
                model.activeDialog = nil
                self.recover(chosen)
            }
        }
    }
    #endif

    // MARK: Preferences

    func applyEnginePreferences() {
        guard let engine = model?.engine else { return }
        let p = Preferences.shared
        try? engine.setJavascriptEnabled(on: p.javascript)
        try? engine.setDateFormat(format: p.dateFormat)
        try? engine.setDateLanguage(code: p.dateLanguage)
    }

    /// Reading colours on every open document (and new ones as they open).
    func applyReadingColors() {
        guard let model else { return }
        let colors = Preferences.shared.readingColors
        for tab in tabs(model) where appliedReading[tab.id] != .some(colors) {
            appliedReading[tab.id] = .some(colors)
            if (try? model.engine.setReadingColors(document: tab.id, colors: colors)) == true {
                tab.renderer.invalidate()
                tab.revision += 1
            }
        }
    }

    /// React to tabs opening and closing at once (view defaults, last view, reading colours).
    private func observeTabs() {
        guard let model else { return }
        withObservationTracking { _ = tabs(model).map(\.id) } onChange: { [weak self] in
            Task { @MainActor in
                self?.tabsChanged()
                self?.observeTabs()
            }
        }
    }

    private func tabsChanged() {
        guard let model else { return }
        let open = tabs(model)
        let ids = Set(open.map(\.id))
        for tab in open where !known.contains(tab.id) {
            opened(tab)
        }
        for gone in known.subtracting(ids) {
            stamps[gone] = nil
            diskChanged.remove(gone)
            dismissedDisk.remove(gone)
            appliedReading[gone] = nil
            recovery.remove(document: gone)
        }
        known = ids
        LastViews.remember(open)
        applyReadingColors()
    }

    /// A document just opened: the Documents and view defaults, its last view, the default mode.
    private func opened(_ tab: DocumentTab) {
        guard let first = model else { return }
        let model = owner(tab, first)
        let p = Preferences.shared
        p.applyViewDefaults(to: tab)
        if p.restoreLastView, !p.alwaysDefaultView, let url = tab.url, let view = LastViews.view(for: url) {
            view.apply(to: tab)
        }
        if let url = tab.url, let page = sessionPages.removeValue(forKey: url.standardizedFileURL.path) {
            tab.go(to: page, recordHistory: false)
        }
        if p.defaultMode != .allTools, model.mode == .allTools, model.tabs.count == 1 {
            model.switchMode(p.defaultMode)
        }
        stamps[tab.id] = tab.url.flatMap(Self.stamp)
    }

    // MARK: Ticks

    private func tick() {
        guard let model else { return }
        ticks += 1
        if Preferences.shared.reloadChangedFiles { watchFiles(model) }
        LastViews.remember(tabs(model).filter { known.contains($0.id) })
        if ticks % 60 == 0 { autosave(model) }
        if ticks % 5 == 0 { recovery.prune(keeping: Set(tabs(model).filter(\.isDirty).map(\.id))) }
    }

    static func stamp(_ url: URL) -> FileStamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return FileStamp(size: UInt64(size), modified: modified)
    }

    /// A clean document reloads in place; a changed one gets the "changed on disk" notice.
    private func watchFiles(_ model: AppModel) {
        for tab in tabs(model) {
            guard let url = tab.url, let now = Self.stamp(url) else { continue }
            guard let before = stamps[tab.id] else { stamps[tab.id] = now; continue }
            guard now != before else { continue }
            // Compared off the main thread (it reads the whole file). A change during a comparison
            // is looked at once that one is done, as the stamp then still differs.
            guard comparing.insert(tab.id).inserted else { continue }
            stamps[tab.id] = now
            let engine = model.engine
            let id = tab.id
            Task {
                let differs = await Task.detached(priority: .userInitiated) { (try? engine.diskDiffers(document: id)) == true }.value
                comparing.remove(id)
                // Our own saves write what the engine already has.
                guard differs, known.contains(id) else { return }
                if tab.isDirty {
                    diskChanged.insert(id)
                    dismissedDisk.remove(id)
                    noticeVersion += 1
                } else {
                    reload(tab)
                }
            }
        }
    }

    /// Documents whose file is being compared with what the engine has.
    private var comparing: Set<UInt64> = []

    /// Bumped when a notice this area shows appears or goes, so the notice area redraws.
    var noticeVersion = 0 { didSet { NoticeObserver.shared.version = noticeVersion } }

    func showsDiskNotice(_ tab: DocumentTab) -> Bool { diskChanged.contains(tab.id) && !dismissedDisk.contains(tab.id) }

    func dismissDiskNotice(_ tab: DocumentTab) {
        dismissedDisk.insert(tab.id)
        noticeVersion += 1
    }

    /// Reload: the file as it is on disk, keeping the tab, page and zoom.
    func reload(_ tab: DocumentTab) {
        guard let first = model else { return }
        let model = owner(tab, first)
        let page = tab.currentPage
        model.applyEdit(tab) { try model.engine.reloadFromDisk(document: tab.id) }
        tab.go(to: page, recordHistory: false)
        diskChanged.remove(tab.id)
        dismissedDisk.remove(tab.id)
        appliedReading[tab.id] = nil
        applyReadingColors()
        if let url = tab.url { stamps[tab.id] = Self.stamp(url) }
        noticeVersion += 1
    }

    // MARK: Recovery

    /// An autosave is still writing.
    private var autosaving = false

    private func autosave(_ model: AppModel) {
        guard !autosaving else { return }
        autosaving = true
        let engine = model.engine
        Task {
            defer { autosaving = false }
            let snapshots = await Task.detached(priority: .utility) { (try? engine.autosaveSnapshots()) ?? [] }.value
            for snapshot in snapshots where await !recovery.write(snapshot) {
                // A full disk, say: the engine offers the snapshot again at the next autosave.
                try? engine.autosaveFailed(document: snapshot.document)
            }
        }
    }

    /// Password-protected recovery files waiting for their password, first in front.
    private(set) var passwordQueue: [RecoveryStore.Entry] = []
    /// The last password tried for the front entry was wrong.
    private(set) var passwordWasWrong = false

    /// Recover: open each chosen file with its unsaved changes; Discard deletes them. An encrypted
    /// one asks for its password (upstream hands it to the password prompt, which finishes the
    /// recovery once it opens); cancelling that keeps its recovery file for the next start.
    func recover(_ entries: [RecoveryStore.Entry]) {
        guard model != nil else { return }
        for entry in entries {
            switch open(entry, password: nil) {
            case .needsPassword: passwordQueue.append(entry)
            case .opened, .failed, .wrongPassword: break
            }
        }
        leftovers.removeAll()
        askNextPassword()
    }

    enum RecoverOutcome: Equatable { case opened, needsPassword, wrongPassword, failed }

    @discardableResult
    func open(_ entry: RecoveryStore.Entry, password: String?) -> RecoverOutcome {
        guard let model else { return .failed }
        guard let bytes = recovery.bytes(of: entry) else {
            model.toast(String(localized: "Couldn’t recover \(entry.meta.name): its recovery file can’t be read."))
            return .failed
        }
        do {
            let summary = try model.engine.openRecovered(name: entry.meta.name, bytes: bytes, path: entry.meta.path, password: password)
            let tab = DocumentTab(summary: summary, url: entry.meta.path.map { URL(fileURLWithPath: $0) }, engine: model.engine)
            model.tabs.append(tab)
            model.activate(tab.id)
            recovery.adopt(entry, as: summary.id)
            return .opened
        } catch BridgeError.PasswordRequired {
            return .needsPassword
        } catch BridgeError.WrongPassword {
            return .wrongPassword
        } catch {
            model.errorMessage = String(localized: "Couldn’t recover \(entry.meta.name): \(error.userMessage)")
            return .failed
        }
    }

    /// The entry the recovery password sheet asks about.
    var passwordEntry: RecoveryStore.Entry? { passwordQueue.first }

    /// The password sheet's Open: on success the next encrypted file asks; a wrong one asks again.
    func submitPassword(_ password: String) {
        guard let entry = passwordQueue.first else { return }
        switch open(entry, password: password) {
        case .wrongPassword, .needsPassword:
            passwordWasWrong = true
        case .opened, .failed:
            passwordQueue.removeFirst()
            passwordWasWrong = false
        }
    }

    /// The password sheet's Cancel: this file stays in the recovery folder, offered at the next start.
    func skipPassword() {
        guard !passwordQueue.isEmpty else { return }
        passwordQueue.removeFirst()
        passwordWasWrong = false
    }

    /// Show the password sheet for the next waiting file, once the current sheet has gone.
    func askNextPassword() {
        guard let model, !passwordQueue.isEmpty else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !self.passwordQueue.isEmpty else { return }
            if model.activeDialog == nil { model.activeDialog = "recovery-password" }
        }
    }

    func discardLeftovers() {
        leftovers.forEach(recovery.discard)
        leftovers.removeAll()
    }

    // MARK: Last session

    /// Pages last session's files showed, by standardized path, applied as each one opens.
    private var sessionPages: [String: Int] = [:]
    /// The restore in progress (tests wait for it).
    private(set) var restoring: Task<Void, Never>?

    /// With Reopen on: last session's files at the pages they showed, its active tab in front.
    /// Files that are gone, already open, or in `skipping` are left out. Files open one after
    /// another so the tabs keep their order; only the first encrypted file's password prompt waits
    /// (the others stay closed, in Recent files), as in upstream.
    func restoreLastSession(skipping: Set<String> = [], session: LastSession.Saved = LastSession.load()) {
        guard let model, Preferences.shared.reopenLastSession else { return }
        let skip = Set(skipping.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let files = session.files.filter { file in
            let path = URL(fileURLWithPath: file.path).standardizedFileURL.path
            return !skip.contains(path) && FileManager.default.fileExists(atPath: path)
                && !model.tabs.contains { $0.url?.standardizedFileURL.path == path }
        }
        guard !files.isEmpty else { return }
        let existing = Set(model.tabs.map(\.id))
        restoring = Task { @MainActor in
            var activeID: UInt64?
            var restored: Set<UInt64> = []
            var firstPrompt: AppModel.PasswordPrompt?
            for file in files {
                let url = URL(fileURLWithPath: file.path).standardizedFileURL
                sessionPages[url.path] = file.page
                let before = (model.tabs.count, model.passwordPrompt?.id, model.errorMessage)
                model.open(url: url)
                // Wait for this open to finish: a new tab, a password prompt or an error.
                for _ in 0..<200 {
                    if model.tabs.contains(where: { $0.url?.standardizedFileURL == url }) || model.passwordPrompt?.id != before.1 || model.errorMessage != before.2 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if let prompt = model.passwordPrompt, prompt.id != before.1 {
                    if let firstPrompt { model.passwordPrompt = firstPrompt } else { firstPrompt = prompt }
                    sessionPages[url.path] = nil
                }
                if let tab = model.tabs.first(where: { $0.url?.standardizedFileURL == url }) {
                    // The page applies when the tab is seen opening; set it here too in case it was already seen.
                    if sessionPages.removeValue(forKey: url.path) != nil { tab.go(to: file.page, recordHistory: false) }
                    restored.insert(tab.id)
                    if session.active.map({ URL(fileURLWithPath: $0).standardizedFileURL }) == url { activeID = tab.id }
                }
            }
            // Files opened from Finder or the command line meanwhile go after the session, in front.
            let newcomers = model.tabs.filter { !existing.contains($0.id) && !restored.contains($0.id) }
            if !newcomers.isEmpty {
                model.tabs = model.tabs.filter { !newcomers.map(\.id).contains($0.id) } + newcomers
                model.activate(newcomers.last?.id)
            } else if let activeID {
                model.activate(activeID)
            }
            restoring = nil
        }
    }

    private func shutdown() {
        guard let model else { return }
        LastViews.remember(tabs(model))
        if Preferences.shared.reopenLastSession {
            LastSession.save(tabs(model), active: AppWindows.shared.frontModel.activeTabID ?? model.activeTabID)
        } else {
            LastSession.clear()
        }
        // A clean quit leaves nothing to recover.
        recovery.clearOwn()
    }
}

/// Lets the notice area redraw when the disk-changed set changes (it observes `version`).
@MainActor
@Observable
final class NoticeObserver {
    static let shared = NoticeObserver()
    var version = 0
}

// MARK: - Last session and last views (upstream persist/last_session.rs, last_view.rs)

enum LastSession {
    struct File: Codable { var path: String; var page: Int }
    struct Saved: Codable { var files: [File] = []; var active: String? }
    static let key = "last_session"
    static let maxFiles = 64

    @MainActor
    static func save(_ tabs: [DocumentTab], active: UInt64?) {
        let files = tabs.compactMap { t in t.url.map { File(path: $0.path, page: t.currentPage) } }.prefix(maxFiles)
        let saved = Saved(files: Array(files), active: tabs.first { $0.id == active }?.url?.path)
        if let data = try? JSONEncoder().encode(saved) { AppModel.storage.set(data, forKey: key) }
    }

    static func load() -> Saved {
        guard let data = AppModel.storage.data(forKey: key), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return Saved() }
        return saved
    }

    static func clear() { AppModel.storage.removeObject(forKey: key) }
}

enum LastViews {
    struct View: Codable, Equatable {
        var path: String
        var page: Int
        var zoom: String
        var display: String
        var cover: Bool

        @MainActor
        func apply(to tab: DocumentTab) {
            switch zoom {
            case "fit-width": tab.fit = .width
            case "fit-page": tab.fit = .page
            default:
                if let percent = Double(zoom.trimmingCharacters(in: CharacterSet(charactersIn: "%"))) {
                    tab.fit = .none
                    tab.zoom = min(max(percent, 8), 6400) / 100
                }
            }
            tab.layout = switch display {
            case "single": .single
            case "two-up": .twoUp
            case "two-page": .twoUpContinuous
            default: .continuous
            }
            tab.coverPage = cover
            tab.go(to: page, recordHistory: false)
        }
    }

    static let key = "last_views"
    static let limit = 100
    @MainActor private static var cache: [View]?

    @MainActor
    static var all: [View] {
        if let cache { return cache }
        let loaded = AppModel.storage.data(forKey: key).flatMap { try? JSONDecoder().decode([View].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    @MainActor
    static func view(for url: URL) -> View? { all.first { $0.path == url.path } }

    /// Remember the open views (newest first), when Restore the last view is on.
    @MainActor
    static func remember(_ tabs: [DocumentTab]) {
        guard Preferences.shared.restoreLastView else { return }
        let open: [View] = tabs.compactMap { t in
            guard let url = t.url else { return nil }
            let zoom = switch t.fit {
            case .width: "fit-width"
            case .page: "fit-page"
            default: "\(String(format: "%g", (t.zoom * 1000).rounded() / 10))%"
            }
            let display = switch t.layout {
            case .single: "single"
            case .continuous: "continuous"
            case .twoUp: "two-up"
            case .twoUpContinuous: "two-page"
            }
            return View(path: url.path, page: t.currentPage, zoom: zoom, display: display, cover: t.coverPage)
        }
        let paths = Set(open.map(\.path))
        let merged = Array((open + all.filter { !paths.contains($0.path) }).prefix(limit))
        guard merged != all else { return }
        cache = merged
        if let data = try? JSONEncoder().encode(merged) { AppModel.storage.set(data, forKey: key) }
    }
}
