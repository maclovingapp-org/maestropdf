import AppKit
import Observation
import SwiftUI

/// The open document windows and their models: which one is in front, which window shows which
/// model, and moving a tab from one window to another (see `Docs/MULTI-WINDOW.md`).
@MainActor
@Observable
final class AppWindows {
    static let shared = AppWindows()

    /// The first window's model. It lives as long as the app, so closing the last window and
    /// clicking the Dock brings its documents back, as before there were several windows.
    @ObservationIgnored private(set) lazy var primary = AppModel(library: .shared)

    /// The models of the open windows, in the order the windows opened.
    private(set) var models: [AppModel] = []
    /// The model of the main (front) window.
    private(set) var front: AppModel?

    /// The model menus, the Dock and services act on: the front window's, else the newest
    /// window's, else the first window's model (no window open).
    var frontModel: AppModel { front ?? models.last ?? primary }

    /// Opens a `main` window carrying a token (SwiftUI's `openWindow`, captured by the menus).
    @ObservationIgnored var opener: ((UUID) -> Void)?

    /// A window's model built before its window opens (a tab moved to a new window).
    private struct Pending {
        let model: AppModel
        let frame: NSRect?
    }

    @ObservationIgnored private var pending: [UUID: Pending] = [:]
    /// Models a window has taken (or is about to show), so two windows never share one.
    @ObservationIgnored private var claimed: Set<ObjectIdentifier> = []
    /// Where a new window goes, keyed by its model.
    @ObservationIgnored private var frames: [ObjectIdentifier: NSRect] = [:]
    @ObservationIgnored private var observers: [ObjectIdentifier: [NSObjectProtocol]] = [:]
    @ObservationIgnored private var guards: [ObjectIdentifier: WindowCloseGuard] = [:]

    // MARK: Windows and models

    /// The model for a window that is opening: the one built for `token`, else the first
    /// window's model while no window shows it, else a new, empty one.
    func claim(_ token: UUID?) -> AppModel {
        if let token, let waiting = pending.removeValue(forKey: token) {
            if let frame = waiting.frame { frames[ObjectIdentifier(waiting.model)] = frame }
            return waiting.model
        }
        if !claimed.contains(ObjectIdentifier(primary)) {
            claimed.insert(ObjectIdentifier(primary))
            return primary
        }
        let model = AppModel(library: primary.library)
        claimed.insert(ObjectIdentifier(model))
        return model
    }

    /// Add `model` as a window's model; with `window`, also watch it for focus and closing and
    /// guard it against closing with unsaved documents. Tests register models without windows.
    func register(_ model: AppModel, window: NSWindow? = nil) {
        if !models.contains(where: { $0 === model }) { models.append(model) }
        claimed.insert(ObjectIdentifier(model))
        if front == nil { front = model }
        guard let window, model.window !== window else { return }
        model.window = window
        window.isDocumentEdited = model.tabs.contains(where: \.isDirty)
        let frame = frames.removeValue(forKey: ObjectIdentifier(model))
        if let frame { window.setFrame(frame, display: true) }
        let center = NotificationCenter.default
        observers[ObjectIdentifier(window)] = [
            center.addObserver(forName: NSWindow.didBecomeMainNotification, object: window, queue: .main) { [weak self, weak model] _ in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    self.front = model
                }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak model] _ in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    self.windowWillClose(model)
                }
            },
        ]
        if window.isMainWindow || window.isKeyWindow { front = model }
        // SwiftUI sets its own window delegate after the content appears; wrap it once it has.
        Task { @MainActor [weak self, weak window, weak model] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, let window, let model, model.window === window else { return }
            if let frame, window.frame != frame { window.setFrame(frame, display: true) }
            self.installCloseGuard(model, window)
        }
    }

    /// Remove `model` (its window closed; tests call it directly).
    func unregister(_ model: AppModel) {
        if let window = model.window {
            let id = ObjectIdentifier(window)
            observers.removeValue(forKey: id)?.forEach { NotificationCenter.default.removeObserver($0) }
            guards[id] = nil
        }
        model.window = nil
        models.removeAll { $0 === model }
        claimed.remove(ObjectIdentifier(model))
        if front === model { front = models.last }
    }

    private func installCloseGuard(_ model: AppModel, _ window: NSWindow) {
        // Install once: never wrap the guard inside itself.
        guard !(window.delegate is WindowCloseGuard) else { return }
        let closeGuard = WindowCloseGuard()
        closeGuard.model = model
        closeGuard.original = window.delegate
        window.delegate = closeGuard
        guards[ObjectIdentifier(window)] = closeGuard
    }

    /// A window closed (after its guard let it). With other windows still open its documents
    /// close with it; the last window keeps them (the app quits, or a Dock click shows them
    /// again in the first window's model).
    func windowWillClose(_ model: AppModel) {
        unregister(model)
        if models.contains(where: { $0.library === model.library }) {
            model.closeAllTabs()
            model.rememberSession()
        } else if model !== primary, model.library === primary.library {
            model.tabs.map(\.id).forEach { move($0, from: model, to: primary) }
        }
    }

    /// The model whose window is `window`.
    func model(for window: NSWindow?) -> AppModel? {
        guard let window else { return nil }
        return models.first { $0.window === window }
    }

    /// The registered models that share `model`'s engine; `model` itself first when it isn't
    /// registered (tests, or a window that just closed).
    func models(sharing model: AppModel) -> [AppModel] {
        let same = models.filter { $0.library === model.library }
        return same.contains { $0 === model } ? same : [model] + same
    }

    /// Every open tab, in every window that shares `model`'s engine.
    func allTabs(sharing model: AppModel) -> [DocumentTab] {
        models(sharing: model).flatMap(\.tabs)
    }

    /// The other window that has `url` open.
    func owner(ofFile url: URL, besides model: AppModel) -> AppModel? {
        let path = url.standardizedFileURL
        return models.first { other in
            other !== model && other.library === model.library && other.tabs.contains { $0.url?.standardizedFileURL == path }
        }
    }

    /// The window (sharing `model`'s engine) that holds document `id`.
    func owner(ofTab id: UInt64, sharing model: AppModel) -> AppModel? {
        models(sharing: model).first { $0.tab(id) != nil }
    }

    /// Show `model`'s window in front.
    func bringForward(_ model: AppModel) {
        front = model
        guard let window = model.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Moving tabs

    /// Move document `id` from `source`'s window to `target`'s, at `index` (the end if nil). The
    /// document stays open in the shared engine, with its unsaved changes and undo.
    @discardableResult
    func move(_ id: UInt64, from source: AppModel, to target: AppModel, at index: Int? = nil) -> Bool {
        guard source !== target, source.library === target.library, let tab = source.detach(id) else { return false }
        target.attach(tab, at: index)
        closeIfEmpty(source)
        return true
    }

    /// Every other window's tabs into `target` (Window › Merge All Windows).
    func mergeAll(into target: AppModel) {
        for other in models where other !== target && other.library === target.library {
            other.tabs.map(\.id).forEach { move($0, from: other, to: target) }
        }
        bringForward(target)
    }

    /// Give document `id` its own window, built first with the tab in it. `point` (screen
    /// coordinates) is where the tab was dropped; the window's top bar goes under it. Needs a
    /// second tab: the only tab already has its window.
    @discardableResult
    func newWindow(with id: UInt64, from source: AppModel, at point: NSPoint? = nil) -> AppModel? {
        // Without an opener (the menus haven't been built yet) the tab stays where it is.
        guard let opener, source.tabs.count > 1, source.tab(id) != nil else { return nil }
        let model = AppModel(library: source.library)
        model.takeWorkspace(from: source)
        guard let tab = source.detach(id) else { return nil }
        model.attach(tab)
        let token = UUID()
        pending[token] = Pending(model: model, frame: source.window.map { Self.frame(for: $0.frame, droppedAt: point) })
        claimed.insert(ObjectIdentifier(model))
        opener(token)
        return model
    }

    /// The new window's frame: the source window's size, its top bar under the pointer (or
    /// cascaded from the source window), kept on the pointer's screen.
    static func frame(for source: NSRect, droppedAt point: NSPoint?) -> NSRect {
        var frame = source
        if let point {
            frame.origin = NSPoint(x: point.x - 160, y: point.y + 26 - frame.height)
        } else {
            frame.origin = NSPoint(x: source.minX + 28, y: source.minY - 28)
        }
        let screen = NSScreen.screens.first { $0.frame.contains(point ?? NSPoint(x: source.midX, y: source.midY)) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            frame.origin.x = min(max(frame.minX, visible.minX), max(visible.maxX - frame.width, visible.minX))
            frame.origin.y = min(max(frame.minY, visible.minY), max(visible.maxY - frame.height, visible.minY))
        }
        return frame
    }

    /// A window whose last tab moved away closes, unless it is the only window.
    private func closeIfEmpty(_ model: AppModel) {
        guard model.tabs.isEmpty, !model.combineOpen, models.filter({ $0 !== model }).contains(where: { $0.window != nil }) else { return }
        model.window?.performClose(nil)
    }

    // MARK: Dragging a tab out

    /// What a tab drag that nobody took should do, from where the pointer let go.
    enum DragOutcome: Equatable {
        /// Over its own window: nothing.
        case stay
        /// Over another window: move the tab there.
        case join(ObjectIdentifier)
        /// Outside every window: its own window.
        case newWindow
    }

    /// `windows` lists each window's model and frame, front to back.
    static func outcome(of point: NSPoint, source: AppModel, windows: [(model: AppModel, frame: NSRect)]) -> DragOutcome {
        guard let hit = windows.first(where: { $0.frame.contains(point) }) else { return .newWindow }
        return hit.model === source ? .stay : .join(ObjectIdentifier(hit.model))
    }

    /// A drag of document `id` from `source`'s tab strip ended without a drop target.
    func tabDragEnded(_ id: UInt64, from source: AppModel, at point: NSPoint) {
        guard source.tab(id) != nil else { return }  // a drop already took it
        // Front to back, so the window on top wins where windows overlap.
        let ordered = NSApp.orderedWindows.compactMap { window -> (model: AppModel, frame: NSRect)? in
            guard window.isVisible, let model = model(for: window), model.library === source.library else { return nil }
            return (model, window.frame)
        }
        switch Self.outcome(of: point, source: source, windows: ordered) {
        case .stay:
            break
        case .join(let target):
            guard let model = models.first(where: { ObjectIdentifier($0) == target }) else { return }
            if move(id, from: source, to: model) { bringForward(model) }
        case .newWindow:
            newWindow(with: id, from: source, at: point)
        }
    }
}

extension AppModel {
    /// Take tab `id` out of this window without closing its document (it is moving to another
    /// window): no close hooks run and the engine keeps it open.
    func detach(_ id: UInt64) -> DocumentTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        if pendingClose == id { pendingClose = nil }
        if let offer = tabDropOffer, offer.dragged == id || offer.target == id { tabDropOffer = nil }
        if activeTabID == id {
            activate(tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id)
        } else {
            refreshCommands()
        }
        return tab
    }

    /// Show a tab from another window here, at `index` (the end if nil), and make it active.
    func attach(_ tab: DocumentTab, at index: Int? = nil) {
        if !tabs.contains(where: { $0.id == tab.id }) {
            tabs.insert(tab, at: min(max(index ?? tabs.count, 0), tabs.count))
        }
        activate(tab.id)
        if mode == .allTools, allToolsExpanded { allToolsExpanded = false }
    }

    /// Start a new window looking like `other`: its mode, panels and pane widths.
    func takeWorkspace(from other: AppModel) {
        mode = other.mode == .read ? .allTools : other.mode
        leftOpen = other.leftOpen
        leftPanel = other.leftPanel
        rightPanel = other.mode == .read ? other.rightBeforeRead : other.rightPanel
        lastRightPanel = other.lastRightPanel
        quickTool = mode == .edit ? .editText : .select
        toolsPaneWidth = other.toolsPaneWidth
        inspectorWidth = other.inspectorWidth
    }

    /// Close every tab (the window is closing while others stay open).
    func closeAllTabs() {
        tabs.map(\.id).forEach { close($0) }
    }

    /// The tab with document `id` here or in another window sharing this engine.
    func anyTab(_ id: UInt64) -> DocumentTab? {
        tab(id) ?? AppWindows.shared.owner(ofTab: id, sharing: self)?.tab(id)
    }

    /// Tab menu and Window menu: Move Tab to New Window.
    func moveTabToNewWindow(_ id: UInt64) {
        AppWindows.shared.newWindow(with: id, from: self)
    }

    /// A tab dropped on this window's tab strip: from this window it moves to `index`; from
    /// another, it joins this window there.
    func receiveTab(_ id: UInt64, at index: Int?) {
        if let from = tabs.firstIndex(where: { $0.id == id }) {
            let tab = tabs.remove(at: from)
            tabs.insert(tab, at: min(index ?? tabs.count, tabs.count))
            activate(id)
        } else if let source = AppWindows.shared.owner(ofTab: id, sharing: self) {
            AppWindows.shared.move(id, from: source, to: self, at: index)
            AppWindows.shared.bringForward(self)
        }
    }
}
