import AppKit
import Foundation
import SwiftUI

/// Dispatches registry commands (`crates/engine/src/commands.rs`) to their handlers.
///
/// Each feature area owns one `register…` function in its own file (`Features/<Area>/…Commands.swift`)
/// and adds its handlers there; `registerAll` is the only shared list.
@MainActor
final class CommandRouter {
    typealias Handler = @MainActor (AppModel) -> Void
    typealias Condition = @MainActor (AppModel) -> Bool
    private var handlers: [String: Handler] = [:]
    /// Context-dependent handlers, tried newest first before the plain handler (for example Copy
    /// goes to the selected comment, the organize grid, edited content, or page text).
    private var conditional: [String: [(when: Condition, run: Handler)]] = [:]
    private(set) var tabCloseHandlers: [@MainActor (UInt64) -> Void] = []
    private(set) var historyHandlers: [@MainActor (DocumentTab) -> Void] = []
    typealias AreaOverlayFactory = @MainActor (DocumentTab) -> AnyView
    private(set) var documentOverlays: [(key: String, make: AreaOverlayFactory)] = []

    /// Called after undo, redo or revert changed a document (clear selections, close editors).
    func onHistoryStep(_ handler: @escaping @MainActor (DocumentTab) -> Void) { historyHandlers.append(handler) }

    /// A layer over the whole document area (not per page): progress cards, floating tool bars.
    /// It lays itself out in the area between the floating panels and should pass clicks through
    /// where it draws nothing.
    func documentOverlay(_ key: String, _ make: @escaping AreaOverlayFactory) { documentOverlays.append((key, make)) }

    func on(_ id: String, _ handler: @escaping Handler) {
        handlers[id] = handler
    }

    /// Handle `id` only while `when` is true; otherwise the next conditional or the plain handler runs.
    func on(_ id: String, when: @escaping Condition, _ handler: @escaping Handler) {
        conditional[id, default: []].insert((when, handler), at: 0)
    }

    /// Called after a tab closes, with its id, so an area can drop per-document state.
    func onTabClose(_ handler: @escaping @MainActor (UInt64) -> Void) {
        tabCloseHandlers.append(handler)
    }

    func handles(_ id: String) -> Bool { handlers[id] != nil || conditional[id] != nil }

    // Views that feature areas provide, by key.
    typealias ViewFactory = @MainActor () -> AnyView
    private(set) var toolPanels: [String: ViewFactory] = [:]
    private(set) var rightPanels: [RightPanel: ViewFactory] = [:]
    private(set) var dialogs: [String: ViewFactory] = [:]
    private(set) var workspaces: [String: ViewFactory] = [:]
    typealias PageOverlayFactory = @MainActor (PageContext) -> AnyView
    private(set) var pageOverlays: [(key: String, make: PageOverlayFactory)] = []
    private(set) var pageMenus: [(key: String, make: PageOverlayFactory)] = []

    /// Items for the page's right-click menu (Add bookmark, Take a snapshot…), in registration order.
    /// Overlays that show their own menus on their elements keep them.
    func pageMenu(_ key: String, _ make: @escaping PageOverlayFactory) { pageMenus.append((key, make)) }

    /// A custom left panel for a catalogue group (replaces the generic item list).
    func toolPanel(_ groupID: String, _ make: @escaping ViewFactory) { toolPanels[groupID] = make }
    /// The content of a right inspector panel.
    func rightPanel(_ panel: RightPanel, _ make: @escaping ViewFactory) { rightPanels[panel] = make }
    /// A sheet shown when `AppModel.activeDialog == key`.
    func dialog(_ key: String, _ make: @escaping ViewFactory) { dialogs[key] = make }
    /// A view that fills the centre area ("home", "combine", "organize", "compare").
    func workspace(_ key: String, _ make: @escaping ViewFactory) { workspaces[key] = make }
    /// A layer drawn over every visible page (annotations, form fields, tool interactions), in
    /// registration order. Coordinates: `PageContext.toView` maps PDF points to the page view.
    func pageOverlay(_ key: String, _ make: @escaping PageOverlayFactory) { pageOverlays.append((key, make)) }

    var handledCommands: Set<String> { Set(handlers.keys).union(conditional.keys) }

    /// Run the handler; `false` when no area handles the command yet.
    @discardableResult
    func run(_ id: String, in model: AppModel) -> Bool {
        if let match = conditional[id]?.first(where: { $0.when(model) }) {
            match.run(model)
            return true
        }
        guard let handler = handlers[id] else { return false }
        handler(model)
        return true
    }

    static func registerAll(_ router: CommandRouter) {
        registerShellCommands(router)
        registerFeatureCommands(router)
    }
}

// MARK: - Shell commands (files, view, navigation, window)

extension CommandRouter {
    static func registerShellCommands(_ r: CommandRouter) {
        r.on("file.open") { $0.openDialog() }
        r.on("file.save") { m in if let t = m.activeTab { m.save(t) } }
        r.on("file.save_as") { m in if let t = m.activeTab { m.saveAs(t) } }
        r.on("file.close") { m in
            // ⌘W closes whichever window is in front (Settings, a panel); the document tab only
            // when the main window is.
            if let key = NSApp.keyWindow, key.title != "Maestro PDF" {
                key.performClose(nil)
                return
            }
            if let t = m.activeTab { m.requestClose(t.id) }
        }
        r.on("app.reopen_closed") { $0.reopenClosedTab() }
        r.on("file.clear_recent") { $0.clearRecent() }
        r.on("file.revert") { m in
            guard let t = m.activeTab else { return }
            m.applyEdit(t) { try m.engine.revert(document: t.id) }
            m.historyHooks.forEach { $0(t) }
            m.router.historyHandlers.forEach { $0(t) }
        }
        r.on("app.undo") { m in
            guard let t = m.activeTab else { return }
            m.applyEdit(t) { try m.engine.undo(document: t.id) }
            m.historyHooks.forEach { $0(t) }
            m.router.historyHandlers.forEach { $0(t) }
        }
        r.on("app.redo") { m in
            guard let t = m.activeTab else { return }
            m.applyEdit(t) { try m.engine.redo(document: t.id) }
            m.historyHooks.forEach { $0(t) }
            m.router.historyHandlers.forEach { $0(t) }
        }
        r.on("file.close_all") { m in m.tabs.map(\.id).forEach { m.requestClose($0) } }
        r.on("view.select_tool") { $0.quickTool = .select }
        r.on("view.hand_tool") { $0.quickTool = .hand }
        r.on("view.marquee_zoom") { $0.quickTool = .marqueeZoom }
        r.on("edit.snapshot") { $0.quickTool = .snapshot }
        r.on("edit.column_select") { $0.quickTool = .columnSelect }
        r.on("view.dark_pages") { m in
            Preferences.shared.darkPages.toggle()
            m.toast(Preferences.shared.darkPages
                ? (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? String(localized: "Dark pages on") : String(localized: "Dark pages on. They show while the app is dark."))
                : String(localized: "Dark pages off"))
        }
        r.on("view.read_mode") { m in m.switchMode(m.mode == .read ? .allTools : .read) }
        r.on("view.full_screen") { _ in NSApp.keyWindow?.toggleFullScreen(nil) }
        r.on("view.palette") { $0.showingCommandSearch = true }
        r.on("view.theme") { m in m.theme = m.theme.next }
        r.on("view.theme.system") { $0.theme = .system }
        r.on("view.theme.light") { $0.theme = .light }
        r.on("view.theme.dark") { $0.theme = .dark }
        r.on("view.layout.single") { m in m.activeTab.map { $0.layout = $0.layout.isContinuous ? .continuous : .single } }
        r.on("view.layout.two_up") { m in m.activeTab.map { $0.layout = $0.layout.isContinuous ? .twoUpContinuous : .twoUp } }
        r.on("view.continuous") { m in
            guard let t = m.activeTab else { return }
            switch t.layout {
            case .single: t.layout = .continuous
            case .continuous: t.layout = .single
            case .twoUp: t.layout = .twoUpContinuous
            case .twoUpContinuous: t.layout = .twoUp
            }
        }
        r.on("view.page_gaps") { m in m.activeTab.map { $0.showGaps.toggle() } }
        r.on("view.layout.cover") { m in m.activeTab.map { $0.coverPage.toggle() } }
        r.on("view.fit_width_scrolling") { m in m.activeTab.map { $0.fit = .width; if !$0.layout.isContinuous { $0.layout = .continuous } } }
        r.on("view.fit_one_page") { m in m.activeTab?.fit = .page }
        r.on("view.fit_visible") { m in m.activeTab?.fit = .visible }
        r.on("view.next_tab") { m in m.cycleTab(by: 1) }
        r.on("view.previous_tab") { m in m.cycleTab(by: -1) }
        r.on("view.previous_view") { m in m.activeTab?.stepHistory(forward: false) }
        r.on("view.next_view") { m in m.activeTab?.stepHistory(forward: true) }
        // Pasteboard commands in Organize act on the selected pages (upstream commands.rs:82-105).
        let organizing: CommandRouter.Condition = { m in m.leftPanel == .organize && m.activeTab != nil && !TextEditing.isEditing }
        r.on("edit.copy", when: organizing) { $0.run("page.copy") }
        r.on("edit.cut", when: organizing) { $0.run("page.cut") }
        r.on("edit.paste", when: organizing) { $0.run("page.paste") }
        r.on("edit.delete", when: organizing) { $0.run("page.delete") }
        r.on("view.side_panel") { m in m.toggleRightPanel(m.rightPanel ?? m.lastRightPanel) }
        r.on("view.tools_pane") { m in m.leftOpen.toggle() }
        r.on("view.focus_page_input") { m in m.focusPageField += 1 }
        r.on("ui.dock.reset") { m in
            m.toolsPaneWidth = Metrics.toolsPaneWidth
            m.inspectorWidth = Metrics.inspectorWidth
            Preferences.shared.toolsSide = .left
            Preferences.shared.railSide = .right
        }
        r.on("app.preferences") { _ in SettingsOpener.open() }
        r.on("help.shortcuts") { $0.activeDialog = "shortcuts" }
        r.on("help.about") { _ in AboutOpener.open() }
        // App-level commands that are not in the engine registry (native menu items).
        r.on("app.zoom_in") { m in
            if m.leftPanel == .organize { OrganizeStore.shared.setZoom(OrganizeStore.shared.gridZoom * 1.25); return }
            m.activeTab.map { ViewCommands.zoomStep($0, in: true) }
        }
        r.on("app.zoom_out") { m in
            if m.leftPanel == .organize { OrganizeStore.shared.setZoom(OrganizeStore.shared.gridZoom / 1.25); return }
            m.activeTab.map { ViewCommands.zoomStep($0, in: false) }
        }
        r.on("app.actual_size") { m in m.activeTab.map { $0.fit = .none; $0.zoom = 1 } }
        r.on("app.fit_width") { m in m.activeTab?.fit = .width }
        r.on("app.rotate_view_cw") { m in m.activeTab.map { $0.viewRotation = ($0.viewRotation + 1) % 4 } }
        r.on("app.rotate_view_ccw") { m in m.activeTab.map { $0.viewRotation = ($0.viewRotation + 3) % 4 } }
        r.on("app.next_page") { m in m.activeTab.map { $0.go(to: $0.currentPage + 1, recordHistory: false) } }
        r.on("app.previous_page") { m in m.activeTab.map { $0.go(to: $0.currentPage - 1, recordHistory: false) } }
        r.on("app.first_page") { m in m.activeTab?.go(to: 0) }
        r.on("app.last_page") { m in m.activeTab.map { $0.go(to: $0.pageCount - 1) } }
        for panel in RightPanel.allCases {
            r.on("panel.\(panel.rawValue)") { $0.toggleRightPanel(panel) }
        }
    }
}

enum ViewCommands {
    static let zoomSteps: [Double] = [0.08, 0.12, 0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32, 64]

    @MainActor
    static func zoomStep(_ tab: DocumentTab, in zoomIn: Bool) {
        // Step from the zoom on screen: under Fit Width or Fit Page that isn't the stored zoom.
        let current = tab.fit == .none ? tab.zoom : tab.displayedZoom
        tab.fit = .none
        let next = zoomIn ? zoomSteps.first { $0 > current + 0.001 } : zoomSteps.last { $0 < current - 0.001 }
        tab.zoom = next ?? current
    }
}

/// Opens the Settings window from code (the menu item uses the system's own action).
@MainActor
enum SettingsOpener {
    static var action: (() -> Void)?
    static func open() { action?() }
}

/// Opens the shared Macloving About window.
@MainActor
enum AboutOpener {
    static var action: (() -> Void)?
    static func open() { action?() }
}
