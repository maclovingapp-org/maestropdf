import Foundation

#if DEBUG
/// Debug-build launch arguments for screenshots of this area without driving the UI:
/// `-NavigationPanel pages|bookmarks|layers|attachments|search`, `-NavigationFind <query>`,
/// `-NavigationSelectAll YES`, `-NavigationGoTo <page>:<y>`, `-NavigationSelectLine YES`.
@MainActor
enum ReadingDebug {
    private static var applied = false

    static func apply(_ model: AppModel) {
        guard !applied, model.activeTab != nil else { return }
        applied = true
        let defaults = AppModel.storage
        if let raw = defaults.string(forKey: "NavigationPanel"), let panel = RightPanel(rawValue: raw), model.rightPanel != panel {
            model.toggleRightPanel(panel)
        }
        if let query = defaults.string(forKey: "NavigationFind") {
            ReadingActions.openFind(model, inPanel: model.rightPanel == .search)
            if let tab = model.activeTab { ReadingStore.state(for: tab).find?.query = query }
        }
        if defaults.bool(forKey: "NavigationSelectAll") {
            model.activeTab?.layout = .single
            ReadingActions.selectAll(model)
        }
        // "<page>:<y>": show view-space y of a page (0-based) at the top of the window, after layout.
        if let place = defaults.string(forKey: "NavigationGoTo"), let tab = model.activeTab {
            let parts = place.split(separator: ":").compactMap { Double($0) }
            if parts.count == 2 {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    ReadingActions.show(page: Int(parts[0]), y: CGFloat(parts[1]), tab: tab)
                }
            }
        }
        // Select the first line of the current page, so the selection's action bar shows.
        if defaults.bool(forKey: "NavigationSelectLine"), let tab = model.activeTab,
           let layout = ReadingActions.layout(model, tab: tab, page: tab.currentPage), layout.glyphCount > 0,
           let unit = try? model.engine.textClickUnit(document: tab.id, page: UInt32(tab.currentPage), glyph: 0, clicks: 3) {
            ReadingStore.state(for: tab).selection = ReadingActions.resolve(
                TextSelection(page: tab.currentPage, span: .run(anchor: unit.start, head: unit.end)), in: model, tab: tab)
        }
    }
}
#endif
