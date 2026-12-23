import AppKit
import Observation

/// What every window shares: the engine that holds all open documents (and their undo), the
/// preferences and the lists kept between launches (see `Docs/MULTI-WINDOW.md`). Each window's
/// `AppModel` reads and writes these through forwarding properties.
@MainActor
@Observable
final class AppLibrary {
    /// The app's library. Unit tests that build an `AppModel()` get a fresh one each instead.
    static let shared = AppLibrary()

    @ObservationIgnored let engine = Engine()

    var theme: ThemePreference = .system { didSet { save(theme.rawValue, for: "theme") } }
    var recentFiles: [RecentFile] = []
    var recentLimit = 12 { didSet { save(recentLimit, for: "recentLimit") } }
    var pinnedTools: [String] = [] { didSet { save(pinnedTools, for: "pinnedTools") } }
    var pinnedFolders: [String] = [] { didSet { save(pinnedFolders, for: "pinnedFolders") } }
    /// The tools opened last, newest first.
    var recentTools: [String] = []
    /// Files closed in any window, newest last (Reopen Closed Tab).
    var closedTabs: [URL] = []
    /// Open files and pages remembered between launches.
    @ObservationIgnored var memory = SessionMemory(defaults: AppModel.storage)
    /// The files open when the app last quit (those still on disk), offered on Home until reopened
    /// or dismissed.
    var lastSession: [URL] = []

    init() {
        let defaults = AppModel.storage
        theme = ThemePreference(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system
        recentLimit = defaults.object(forKey: "recentLimit") as? Int ?? 12
        pinnedTools = defaults.stringArray(forKey: "pinnedTools") ?? []
        recentTools = defaults.stringArray(forKey: "recentTools") ?? []
        pinnedFolders = defaults.stringArray(forKey: "pinnedFolders") ?? []
        if let data = defaults.data(forKey: "recentFiles"), let files = try? JSONDecoder().decode([RecentFile].self, from: data) {
            recentFiles = files
        }
        lastSession = memory.files.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func save(_ value: Any, for key: String) {
        AppModel.storage.set(value, forKey: key)
    }
}
