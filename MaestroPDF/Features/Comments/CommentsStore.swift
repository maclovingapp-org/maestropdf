import AppKit
import Observation
import SwiftUI

/// Comments panel order (upstream `SortBy`).
enum CommentSort: String, CaseIterable, Identifiable {
    case page, author, date, type, color
    var id: String { rawValue }
    var title: String {
        switch self {
        case .page: String(localized: "Page")
        case .author: String(localized: "Author")
        case .date: String(localized: "Date")
        case .type: String(localized: "Type")
        case .color: String(localized: "Colour")
        }
    }
}

/// A drag or a click sequence in progress on a page (upstream `Gesture`), in view space.
enum CommentGesture: Equatable {
    /// Drawing with a tool: the stroke, the corners clicked so far, or press and pointer.
    case draw(page: Int, tool: CommentTool, points: [ViewPoint])
    /// Marking text: from the press to the pointer.
    case markText(page: Int, tool: CommentTool, from: ViewPoint, to: ViewPoint)
    case move(page: Int, key: CommentKey, from: ViewPoint, to: ViewPoint)
    /// Resizing by a handle: (dx, dy) ∈ {-1, 0, 1}² says which sides move.
    case resize(page: Int, key: CommentKey, handle: Handle, from: ViewPoint, to: ViewPoint)
    /// Dragging point `point` of a line, connected lines, a polygon or a cloud.
    case reshape(page: Int, key: CommentKey, point: Int, points: [ViewPoint], to: ViewPoint)
    /// Copied comments hanging on the pointer as one bundle until a click places them.
    case place(xfdf: String, count: Int)

    var page: Int? {
        switch self {
        case .draw(let p, _, _), .markText(let p, _, _, _), .move(let p, _, _, _), .resize(let p, _, _, _, _), .reshape(let p, _, _, _, _): p
        case .place: nil
        }
    }
}

struct Handle: Equatable, Hashable {
    let x: Int
    let y: Int
    static let all: [Handle] = [(-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0)].map { Handle(x: $0.0, y: $0.1) }
}

/// The floating card for a new sticky note, text box, callout, caret, replacement or an edit.
struct CommentComposer: Equatable {
    enum Kind: Equatable {
        case note
        /// `to`: the far corner of a dragged box (nil after a click: the box fits its text).
        case textBox(to: ViewPoint?)
        /// Points at `at`; the box's top-left is `box`.
        case callout(box: ViewPoint)
        case caret
        /// Replace the text dragged across from `at` to `to`.
        case replace(to: ViewPoint)
        case edit(CommentKey)
    }
    let page: Int
    /// Anchor in view space.
    let at: ViewPoint
    let kind: Kind
    var text: String

    var title: String {
        switch kind {
        case .note: String(localized: "Sticky note")
        case .textBox: String(localized: "Text box")
        case .callout: String(localized: "Callout")
        case .caret: String(localized: "Inserted text")
        case .replace: String(localized: "Replacement text")
        case .edit: String(localized: "Edit comment")
        }
    }

    var hint: String {
        switch kind {
        case .textBox, .callout: String(localized: "Type text")
        case .caret: String(localized: "Text to insert")
        case .replace: String(localized: "Replacement text")
        default: String(localized: "Add a comment")
        }
    }

    var canPost: Bool {
        if case .edit = kind { return true }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// A released drawing kept painted from its points until a fresh raster of its page shows the
/// annotation (upstream `Settling`), so the stroke doesn't blink out while the page re-renders.
struct SettlingDrawing {
    let page: Int
    let tool: CommentTool
    let points: [ViewPoint]
    let style: CommentStyle
    /// The document revision its annotation arrived in: rasters asked for from then on draw it.
    let revision: Int
    let since: Date

    /// The tools whose drag is kept painted (upstream `CommentView::settle`).
    static func settles(_ tool: CommentTool) -> Bool {
        [.ink, .freehandHighlight, .line, .arrow, .rectangle, .oval].contains(tool)
    }

    /// Longest one stays painted without its raster, and how many are kept.
    static let seconds: TimeInterval = 20
    static let limit = 16

    /// Whether it is still painted on `page` at `revision`, given whether a fresh raster of the
    /// page is on screen.
    func paints(page: Int, revision: Int, fresh: Bool, now: Date = Date()) -> Bool {
        self.page == page && revision >= self.revision && !fresh && now.timeIntervalSince(since) < Self.seconds
    }
}

/// Per-document commenting state (upstream `CommentView`).
@MainActor
@Observable
final class CommentDocState {
    var selected: CommentKey?
    /// The other selected comments.
    var also: [CommentKey] = []
    var gesture: CommentGesture?
    var composer: CommentComposer?
    var reply = ""
    /// Inline edit in the panel: the comment or reply and its text.
    var editing: (key: CommentKey, text: String)?
    var reveal = false
    var addBox = ""
    var search: String?
    var hiddenTypes: Set<String> = []
    var hiddenAuthors: Set<String> = []
    var hiddenStatuses: Set<String> = []
    var hiddenColors: Set<String> = []
    var hiddenChecks: Set<String> = []
    var sort: CommentSort = .page
    var collapsedPages: Set<Int> = []
    /// Where the pointer is over a page (for context menus and rubber bands).
    var hover: (page: Int, at: ViewPoint)?
    /// A comment flashed on the page after a click in the panel.
    var flash: CommentKey?
    /// Released drawings waiting for their page's raster.
    var settling: [SettlingDrawing] = []

    func settle(_ d: SettlingDrawing) {
        guard SettlingDrawing.settles(d.tool) else { return }
        settling.removeAll { d.since.timeIntervalSince($0.since) >= SettlingDrawing.seconds }
        if settling.count >= SettlingDrawing.limit { settling.removeFirst() }
        settling.append(d)
    }

    var selection: [CommentKey] {
        var all = selected.map { [$0] } ?? []
        all += also.filter { $0 != selected }
        return all
    }

    func isSelected(_ k: CommentKey) -> Bool { selected == k || also.contains(k) }

    func selectOnly(_ k: CommentKey) {
        selected = k
        also = []
    }

    func toggle(_ k: CommentKey) {
        if selected == k {
            selected = also.popLast()
        } else if let i = also.firstIndex(of: k) {
            also.remove(at: i)
        } else {
            if let previous = selected { also.append(previous) }
            selected = k
        }
    }

    func selectRange(_ order: [CommentKey], _ k: CommentKey) {
        guard let anchor = selected, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: k) else { return toggle(k) }
        also = order[min(a, b)...max(a, b)].filter { $0 != anchor }
    }

    func clearSelection() {
        selected = nil
        also = []
    }

    var filterActive: Bool {
        !(hiddenTypes.isEmpty && hiddenAuthors.isEmpty && hiddenStatuses.isEmpty && hiddenColors.isEmpty && hiddenChecks.isEmpty)
    }

    func showAll() {
        hiddenTypes = []; hiddenAuthors = []; hiddenStatuses = []; hiddenColors = []; hiddenChecks = []
    }

    /// Undo, redo or revert can renumber annotations anywhere: the selection and editors close,
    /// unsaved editor text with them, rather than a later Post writing it over whatever took the
    /// comment's place (upstream `history_stepped`). Released drawings stop being painted too:
    /// the step may have taken their annotations away. Called through `r.onHistoryStep`.
    func historyStepped() {
        clearSelection()
        editing = nil
        composer = nil
        settling = []
    }

    /// A fresh raster of `page` is on screen: it draws the released drawings itself.
    func pageRendered(_ page: Int) {
        settling.removeAll { $0.page == page }
    }
}

/// Everything the Comments area keeps: commenting preferences, per-document state, the listing
/// cache and the comment clipboard. One per app.
@MainActor
@Observable
final class CommentsStore {
    static let shared = CommentsStore()

    // Preferences (upstream `CommentPrefs`), persisted.
    /// The name on new comments: Settings ▸ Comment's "Name on new comments" (`Preferences`,
    /// the same "author" default), or the login name while that is blank.
    var author: String {
        get {
            let name = Preferences.shared.author.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? commentDefaultAuthor() : name
        }
        set { Preferences.shared.author = String(newValue.prefix(Preferences.maxAuthorChars)) }
    }
    /// Settings ▸ Comment: no hover tip for a highlight without text of its own.
    var hideEmptyHighlightHover: Bool { Preferences.shared.hideEmptyHighlightHover }
    private(set) var styles: [CommentTool: CommentStyle] = [:]
    var pinned: Bool { didSet { AppModel.storage.set(pinned, forKey: Keys.pinned) } }
    /// The tool each flyout group shows (the last one used).
    var groupTool: [CommentTool] = [.note, .highlight, .ink]
    /// Custom colours picked with Other colour… this session, newest first.
    var recentColors: [CommentColor] = []
    /// The user closed the Comments panel while a comment tool was in use.
    var panelClosed = false

    /// Copied comments (XFDF) and how many.
    var clipboard: (xfdf: String, count: Int)?
    /// Summarize comments' sort order.
    var summarySort = "Page"

    @ObservationIgnored private var docs: [UInt64: CommentDocState] = [:]
    @ObservationIgnored private var cache: [UInt64: (revision: Int, listing: CommentListing)] = [:]
    /// Bumped when the listing of any document is refetched, so views reading it redraw.
    private(set) var generation = 0

    private enum Keys {
        static let pinned = "comments.pinned"
        static let styles = "comments.styles"
        static let groups = "comments.groupTools"
    }

    private init() {
        let d = AppModel.storage
        pinned = d.bool(forKey: Keys.pinned)
        var styles: [CommentTool: CommentStyle] = [:]
        let saved = (d.dictionary(forKey: Keys.styles) as? [String: [String: Double]]) ?? [:]
        for tool in CommentTool.allCases {
            var s = commentToolDefaultStyle(tool: tool)
            if let v = saved[tool.command] { Self.decode(v, into: &s) }
            styles[tool] = s
        }
        self.styles = styles
        if let g = d.stringArray(forKey: Keys.groups), g.count == 3 {
            groupTool = g.enumerated().map { i, c in { if let t = CommentTool(command: c), t.group == i { t } else { groupTool[i] } }() }
        }
    }

    // MARK: Styles

    func style(_ tool: CommentTool) -> CommentStyle { styles[tool] ?? commentToolDefaultStyle(tool: tool) }

    func setStyle(_ tool: CommentTool, _ change: (inout CommentStyle) -> Void) {
        var s = style(tool)
        change(&s)
        s.opacity = min(max(s.opacity.isFinite ? s.opacity : 1, 0.1), 1)
        s.width = min(max(s.width.isFinite ? s.width : 1, tool.minWidth), 100)
        if !tool.hasFill { s.fill = nil }
        if !tool.hasBorderColor { s.borderColor = nil }
        if tool != .textBox { s.borderShape = .rectangle }
        styles[tool] = s
        persistStyles()
    }

    func useGroupTool(_ tool: CommentTool) {
        groupTool[tool.group] = tool
        AppModel.storage.set(groupTool.map(\.command), forKey: Keys.groups)
    }

    func rememberColor(_ c: CommentColor) {
        guard CommentSwatches.name(of: c) == nil else { return }
        recentColors.removeAll { CommentSwatches.same($0, c) }
        recentColors.insert(c, at: 0)
        recentColors = Array(recentColors.prefix(5))
    }

    private func persistStyles() {
        var out: [String: [String: Double]] = [:]
        for (tool, s) in styles { out[tool.command] = Self.encode(s) }
        AppModel.storage.set(out, forKey: Keys.styles)
    }

    private static func encode(_ s: CommentStyle) -> [String: Double] {
        var v: [String: Double] = ["r": s.color.red, "g": s.color.green, "b": s.color.blue, "opacity": s.opacity, "width": s.width]
        if let f = s.fill { v["fr"] = f.red; v["fg"] = f.green; v["fb"] = f.blue } else { v["nofill"] = 1 }
        if let b = s.borderColor { v["br"] = b.red; v["bg"] = b.green; v["bb"] = b.blue }
        v["shape"] = s.borderShape == .oval ? 1 : s.borderShape == .circle ? 2 : 0
        if let o = s.fillOpacity { v["fo"] = o }
        if let o = s.textOpacity { v["to"] = o }
        return v
    }

    private static func decode(_ v: [String: Double], into s: inout CommentStyle) {
        if let r = v["r"], let g = v["g"], let b = v["b"] { s.color = CommentColor(red: r, green: g, blue: b) }
        if let o = v["opacity"] { s.opacity = o }
        if let w = v["width"] { s.width = w }
        if let r = v["fr"], let g = v["fg"], let b = v["fb"] { s.fill = CommentColor(red: r, green: g, blue: b) } else if v["nofill"] != nil { s.fill = nil }
        if let r = v["br"], let g = v["bg"], let b = v["bb"] { s.borderColor = CommentColor(red: r, green: g, blue: b) }
        s.borderShape = v["shape"] == 1 ? .oval : v["shape"] == 2 ? .circle : .rectangle
        s.fillOpacity = v["fo"]
        s.textOpacity = v["to"]
    }

    // MARK: Documents

    func state(_ tab: DocumentTab) -> CommentDocState {
        if let s = docs[tab.id] { return s }
        let s = CommentDocState()
        docs[tab.id] = s
        return s
    }

    /// The document's annotations, refetched after every change to it.
    func listing(_ tab: DocumentTab, engine: Engine) -> CommentListing? {
        _ = generation
        let revision = tab.revision
        if let c = cache[tab.id], c.revision == revision { return c.listing }
        guard let listing = try? engine.comments(document: tab.id) else { return nil }
        cache[tab.id] = (revision, listing)
        // An edit made elsewhere (another area's delete, flatten or redaction) may have renumbered
        // or removed what was selected. Undo, redo and revert reset the state outright
        // (`historyStepped`); this only drops keys that no longer exist.
        let present = Set(listing.items.filter { !$0.isReply }.map { CommentKey(page: $0.page, index: $0.index) })
        if let s = docs[tab.id], !(s.selection.allSatisfy(present.contains)) {
            DispatchQueue.main.async {
                if let sel = s.selected, !present.contains(sel) { s.selected = nil }
                s.also.removeAll { !present.contains($0) }
                if let e = s.editing, !listing.items.contains(where: { $0.page == e.key.page && $0.index == e.key.index }) { s.editing = nil }
            }
        }
        return listing
    }

    /// A tab closed (`r.onTabClose`): its commenting state and listing go.
    func forget(_ id: UInt64) {
        docs[id] = nil
        cache[id] = nil
    }

    /// Undo, redo or revert ran on `tab` (`r.onHistoryStep`): its selection and editors close.
    func historyStepped(_ tab: DocumentTab) {
        docs[tab.id]?.historyStepped()
    }

    /// Whether per-document state is kept for `id` (tests).
    func remembers(_ id: UInt64) -> Bool { docs[id] != nil || cache[id] != nil }

    /// Apply an edit that returns a fresh summary; the cached listing goes with the revision.
    @discardableResult
    func apply(_ model: AppModel, _ tab: DocumentTab, _ edit: () throws -> DocumentSummary) -> Bool {
        let before = tab.revision
        model.applyEdit(tab, edit)
        generation += 1
        return tab.revision != before
    }
}
