import Foundation

/// What the app remembers between launches about open documents (owner request, 2026-11-21):
/// the files open when it last ran, for Home's "Reopen" offer, and how each recent file was left
/// (page, zoom, page layout, side panel), so opening it again continues there.
struct SessionMemory {
    static let filesKey = "lastSessionFiles"
    static let pagesKey = "pagePositions"
    /// How many files' views are remembered (the oldest are forgotten first).
    static let pageLimit = 200
    /// The side panel value for "no panel open".
    static let noPanel = "none"

    let defaults: UserDefaults

    /// How one file was left. A nil field keeps what was remembered before.
    struct FileView: Codable, Equatable {
        var path: String
        var page: Int
        var zoom: Double? = nil
        var fit: String? = nil
        var layout: String? = nil
        /// The right-hand panel's id, `noPanel` when none was open.
        var panel: String? = nil
    }

    /// The files open at the end of the last run, in tab order.
    var files: [String] { defaults.stringArray(forKey: Self.filesKey) ?? [] }

    func save(files: [String]) {
        defaults.set(files, forKey: Self.filesKey)
    }

    /// How `path` was left, if remembered.
    func view(for path: String) -> FileView? {
        views.first { $0.path == path }
    }

    /// The page (0-based) `path` was left on, if remembered.
    func page(for path: String) -> Int? { view(for: path)?.page }

    /// Remember each file's view, newest first. Page 0 is remembered too, so a file read back to
    /// its start opens at the start.
    func remember(_ new: [FileView]) {
        guard !new.isEmpty else { return }
        let old = views
        var list = old
        for entry in new.reversed() {
            let before = list.first { $0.path == entry.path }
            list.removeAll { $0.path == entry.path }
            var merged = entry
            merged.page = max(entry.page, 0)
            merged.zoom = entry.zoom ?? before?.zoom
            merged.fit = entry.fit ?? before?.fit
            merged.layout = entry.layout ?? before?.layout
            merged.panel = entry.panel ?? before?.panel
            list.insert(merged, at: 0)
        }
        let kept = Array(list.prefix(Self.pageLimit))
        guard kept != old else { return }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: Self.pagesKey) }
    }

    /// Remember pages only.
    func remember(pages: [(path: String, page: Int)]) {
        remember(pages.map { FileView(path: $0.path, page: $0.page) })
    }

    private var views: [FileView] {
        guard let data = defaults.data(forKey: Self.pagesKey) else { return [] }
        return (try? JSONDecoder().decode([FileView].self, from: data)) ?? []
    }
}
