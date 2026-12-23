import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The comment edits and commands, shared by the page layer, the panel, the menus and the keys.
/// Each edit is one undo step, applied through `AppModel.applyEdit`.
@MainActor
struct CommentActions {
    let model: AppModel
    let tab: DocumentTab
    var store: CommentsStore { .shared }
    var state: CommentDocState { store.state(tab) }
    var engine: Engine { model.engine }
    var listing: CommentListing? { store.listing(tab, engine: engine) }

    init?(_ model: AppModel) {
        guard let tab = model.activeTab else { return nil }
        self.model = model
        self.tab = tab
    }

    init(model: AppModel, tab: DocumentTab) {
        self.model = model
        self.tab = tab
    }

    var allowed: Bool { listing?.allowed ?? false }

    func item(_ key: CommentKey) -> CommentItem? {
        listing?.items.first { $0.page == key.page && $0.index == key.index }
    }

    // MARK: Adding

    /// After a new comment: select it (the newest on its page) and drop a one-shot tool.
    private func added(on page: Int, toolDone: Bool) {
        if let newest = listing?.items.filter({ Int($0.page) == page && $0.isComment }).max(by: { $0.index < $1.index }) {
            state.selectOnly(CommentKey(page: newest.page, index: newest.index))
        }
        if let e = state.editing, e.text.isEmpty { state.editing = nil }
        if toolDone, !store.pinned { model.quickTool = .select }
    }

    func addDrawn(page: Int, tool: CommentTool, points: [ViewPoint]) {
        var added = false
        store.apply(model, tab) {
            guard let s = try engine.addDrawnComment(document: tab.id, page: UInt32(page), tool: tool, points: points, style: store.style(tool), author: store.author) else {
                return tab.summary
            }
            added = true
            return s
        }
        guard added else { return }
        // Keep the stroke painted until the page's new raster shows it.
        state.settle(SettlingDrawing(page: page, tool: tool, points: points, style: store.style(tool), revision: tab.revision, since: Date()))
        self.added(on: page, toolDone: false)
    }

    /// Picking a markup tool with words selected marks them right away (upstream
    /// `run_edit_command`): the Navigation selection's quads, in the tool's style.
    @discardableResult
    func markSelection(with tool: CommentTool) -> Bool {
        guard tool.isMarkup, allowed else { return false }
        let reading = ReadingStore.state(for: tab)
        guard let sel = reading.selection, !sel.quads.isEmpty, tab.summary.pages.indices.contains(sel.page) else { return false }
        reading.clearSelection()
        var added = false
        store.apply(model, tab) {
            guard let s = try engine.addQuadsMarkup(document: tab.id, page: UInt32(sel.page), tool: tool, quads: sel.quads, style: store.style(tool), author: store.author) else {
                return tab.summary
            }
            added = true
            return s
        }
        if added { self.added(on: sel.page, toolDone: false) }
        return added
    }

    func addMarkup(page: Int, tool: CommentTool, from: ViewPoint, to: ViewPoint) {
        var added = false
        store.apply(model, tab) {
            guard let s = try engine.addTextMarkup(document: tab.id, page: UInt32(page), tool: tool, from: from, to: to, style: store.style(tool), author: store.author) else {
                return tab.summary
            }
            added = true
            return s
        }
        if added { self.added(on: page, toolDone: false) }
    }

    func erase(page: Int, path: [ViewPoint]) {
        // Three screen pixels per point of the eraser's thickness, as wide as its preview.
        let radius = 3 * min(max(store.style(.eraser).width, 0.5), 100) / max(tab.displayedZoom, 0.01)
        store.apply(model, tab) {
            try engine.eraseDrawings(document: tab.id, page: UInt32(page), path: path, radius: radius) ?? tab.summary
        }
    }

    /// Post the composer's text.
    func post(_ c: CommentComposer) {
        let text = c.text
        let page = UInt32(c.page)
        switch c.kind {
        case .edit(let key):
            setContents(key, text)
            return
        case .note:
            store.apply(model, tab) { try engine.addTextComment(document: tab.id, page: page, tool: .note, at: c.at, to: nil, text: text, style: store.style(.note), author: store.author) }
        case .textBox(let to):
            store.apply(model, tab) { try engine.addTextComment(document: tab.id, page: page, tool: .textBox, at: c.at, to: to, text: text, style: store.style(.textBox), author: store.author) }
        case .callout(let box):
            store.apply(model, tab) { try engine.addTextComment(document: tab.id, page: page, tool: .callout, at: c.at, to: box, text: text, style: store.style(.callout), author: store.author) }
        case .caret:
            store.apply(model, tab) { try engine.addTextComment(document: tab.id, page: page, tool: .caret, at: c.at, to: nil, text: text, style: store.style(.caret), author: store.author) }
        case .replace(let to):
            store.apply(model, tab) {
                try engine.replaceText(document: tab.id, page: page, from: c.at, to: to, text: text, strike: store.style(.replaceText), caret: store.style(.caret), author: store.author) ?? tab.summary
            }
        }
        added(on: c.page, toolDone: true)
    }

    /// Attach file: pick a file and put its icon at `at`.
    func attach(page: Int, at: ViewPoint) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Attach a file")
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            store.apply(model, tab) {
                try engine.addAttachmentComment(document: tab.id, page: UInt32(page), at: at, name: url.lastPathComponent, data: data, style: store.style(.attach), author: store.author)
            }
            added(on: page, toolDone: false)
        } catch {
            model.toast(String(localized: "Couldn’t read \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }

    /// The panel's "Add a comment": a sticky note near the current page's top-right corner.
    func addFromPanel(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, tab.summary.pages.indices.contains(tab.currentPage) else { return }
        let page = tab.summary.pages[tab.currentPage]
        let at = ViewPoint(x: Double(page.width) - 44, y: 24)
        store.apply(model, tab) {
            try engine.addTextComment(document: tab.id, page: UInt32(tab.currentPage), tool: .note, at: at, to: nil, text: trimmed, style: store.style(.note), author: store.author)
        }
        added(on: tab.currentPage, toolDone: false)
    }

    // MARK: Changing

    func setContents(_ key: CommentKey, _ text: String) {
        store.apply(model, tab) { try engine.setCommentContents(document: tab.id, key: key, text: text) }
    }

    func reply(_ key: CommentKey, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        store.apply(model, tab) { try engine.replyToComment(document: tab.id, key: key, text: t, author: store.author) }
    }

    func setStatus(_ key: CommentKey, _ status: CommentStatus) {
        store.apply(model, tab) { try engine.setCommentStatus(document: tab.id, key: key, status: status, author: store.author) }
    }

    func mark(_ key: CommentKey, _ marked: Bool) {
        store.apply(model, tab) { try engine.markComment(document: tab.id, key: key, marked: marked, author: store.author) }
    }

    func colour(_ keys: [CommentKey], _ c: CommentColor) {
        guard !keys.isEmpty else { return }
        store.apply(model, tab) { try engine.colorComments(document: tab.id, keys: keys, color: c) }
    }

    func delete(_ keys: [CommentKey]) {
        guard !keys.isEmpty else { return }
        state.clearSelection()
        store.apply(model, tab) { try engine.deleteComments(document: tab.id, keys: keys) }
    }

    /// Delete every selected comment (one undo step for several).
    func deleteSelected() {
        let keys = state.selection
        guard allowed, !keys.isEmpty, keys.allSatisfy({ item($0)?.deletable ?? false }) else { return }
        delete(keys)
    }

    func move(_ keys: [CommentKey], dx: Double, dy: Double) {
        let movable = keys.filter { k in item(k).map { !$0.isMarkup && !$0.locked } ?? false }
        guard !movable.isEmpty, dx != 0 || dy != 0 else { return }
        store.apply(model, tab) { try engine.moveComments(document: tab.id, keys: movable, dx: dx, dy: dy) }
    }

    func resize(_ key: CommentKey, to frame: ViewRect) {
        store.apply(model, tab) { try engine.resizeComment(document: tab.id, key: key, frame: frame) }
    }

    func reshape(_ key: CommentKey, points: [ViewPoint]) {
        store.apply(model, tab) { try engine.reshapeComment(document: tab.id, key: key, points: points) }
    }

    /// The arrow keys: one screen pixel, or ten with ⌘ or ⇧.
    func nudge(dx: Double, dy: Double) {
        guard state.gesture == nil, state.composer == nil, let key = state.selected else { return }
        let zoom = max(tab.displayedZoom, 0.01)
        let (vx, vy) = CommentGeometry.unrotate(dx: dx / zoom, dy: dy / zoom, quarterTurns: tab.viewRotation)
        move([key], dx: vx, dy: vy)
    }

    func flatten() {
        state.clearSelection()
        store.apply(model, tab) { try engine.flattenComments(document: tab.id) }
    }

    func toggleHidden() {
        let hidden = listing?.hidden ?? false
        if !hidden { state.clearSelection() }
        store.apply(model, tab) { try engine.setCommentsHidden(document: tab.id, hidden: !hidden) }
    }

    // MARK: Clipboard

    /// Copy the selected comments, each with its replies.
    @discardableResult
    func copySelected() -> Bool {
        let keys = state.selection
        guard !keys.isEmpty else { return false }
        do {
            let xfdf = try engine.copyComments(document: tab.id, keys: keys)
            store.clipboard = (xfdf, keys.count)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(xfdf, forType: .string)
            return true
        } catch {
            model.errorMessage = error.localizedDescription
            return false
        }
    }

    /// The comments to paste: XFDF on the system clipboard, else the app's own copy.
    private var pasteText: String? {
        if let s = NSPasteboard.general.string(forType: .string), copiedCommentCount(xfdf: s) > 0 { return s }
        return store.clipboard?.xfdf
    }

    var canPaste: Bool { store.clipboard != nil }

    /// Paste: at `at` on `page` (the page's menu), or hanging on the pointer until a click.
    func paste(at: (page: Int, point: ViewPoint)? = nil) {
        guard let xfdf = pasteText else {
            model.toast(String(localized: "Copy comments first"))
            return
        }
        guard allowed else {
            model.toast(String(localized: "The document's security settings don't allow this change"))
            return
        }
        let count = Int(copiedCommentCount(xfdf: xfdf))
        guard count > 0 else {
            model.toast(String(localized: "The clipboard holds no comments"))
            return
        }
        if let at {
            place(xfdf, page: at.page, at: at.point)
        } else {
            state.clearSelection()
            state.gesture = .place(xfdf: xfdf, count: count)
            model.toast(String(localized: "Click where the copied comments go; Escape lets them go"))
        }
    }

    func place(_ xfdf: String, page: Int, at: ViewPoint) {
        state.gesture = nil
        let before = Set(listing?.items.map { CommentKey(page: $0.page, index: $0.index) } ?? [])
        store.apply(model, tab) { try engine.pasteComments(document: tab.id, xfdf: xfdf, page: UInt32(page), at: at) }
        // The copies are selected once placed.
        let new = (listing?.items ?? []).filter { $0.isComment && !before.contains(CommentKey(page: $0.page, index: $0.index)) }.map { CommentKey(page: $0.page, index: $0.index) }
        if let first = new.first {
            state.selectOnly(first)
            state.also = Array(new.dropFirst())
        }
    }

    // MARK: Files

    func importComments() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import data")
        panel.message = String(localized: "Comment and form data")
        panel.allowedContentTypes = ["xfdf", "fdf", "pdf", "xml", "xdp", "csv", "txt"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            store.apply(model, tab) { try engine.importComments(document: tab.id, name: url.lastPathComponent, bytes: data) }
        } catch {
            model.toast(String(localized: "Couldn’t read \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }

    func exportComments() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Export comments")
        let stem = (tab.title as NSString).deletingPathExtension
        panel.nameFieldStringValue = "\(stem).xfdf"
        panel.allowedContentTypes = ["xfdf", "fdf"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        if let dir = tab.url?.deletingLastPathComponent() { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bytes = try engine.exportCommentData(document: tab.id, extension: url.pathExtension)
            try bytes.write(to: url, options: .atomic)
            model.toast(String(localized: "Exported to \(url.path)"))
        } catch {
            model.toast(String(localized: "Couldn’t write \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }

    func summarize(sort: String) {
        let stem = (tab.title as NSString).deletingPathExtension
        do {
            let bytes = try engine.summarizeComments(document: tab.id, sort: sort)
            model.openNew(name: String(localized: "Summary of comments on \(stem).pdf"), bytes: bytes)
            model.toast(String(localized: "Created a comment summary"))
        } catch {
            model.toast(String(localized: "Couldn’t summarize comments: \(error.localizedDescription)"))
        }
    }

    /// Save attachment… (or, for a PDF, Open in a new tab).
    func attachment(_ key: CommentKey, open: Bool) {
        do {
            let file = try engine.commentAttachmentFile(document: tab.id, key: key)
            if open {
                model.openNew(name: file.name, bytes: file.data)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = file.name
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try file.data.write(to: url, options: .atomic)
            model.toast(String(localized: "Saved \(url.path)"))
        } catch {
            model.toast(String(localized: "Couldn’t read the attachment: \(error.localizedDescription)"))
        }
    }

    /// Make Current Properties Default: new comments of this kind look like this one.
    func makeDefault(_ key: CommentKey) {
        guard let d = try? engine.commentDefaultFrom(document: tab.id, key: key) else { return }
        store.setStyle(d.tool) { s in
            if let c = d.color { s.color = c }
            if let fill = d.fill { s.fill = fill }
            s.borderColor = d.borderColor
            if let shape = d.borderShape { s.borderShape = shape }
            s.opacity = d.opacity
            s.fillOpacity = d.fillOpacity
            s.textOpacity = d.textOpacity
            if let w = d.width { s.width = w }
        }
        model.toast(String(localized: "New \(d.tool.label.lowercased()) comments will look like this one"))
    }

    func openPanel() {
        if model.rightPanel != .comments { model.toggleRightPanel(.comments) }
        state.reveal = true
    }

    /// Open the composer to edit a comment's text, at its top-right corner.
    func editOnPage(_ key: CommentKey) {
        guard let a = item(key) else { return }
        state.selectOnly(key)
        state.composer = CommentComposer(page: Int(key.page), at: ViewPoint(x: a.frame.x + a.frame.width, y: a.frame.y), kind: .edit(key), text: a.contents ?? "")
    }
}

/// View space (the bridge's) ↔ overlay space (the page view, turned by View ▸ Rotate View).
enum CommentGeometry {
    /// `p` in the page's view space → the page view at `scale`, turned `quarterTurns` clockwise.
    static func toOverlay(_ p: ViewPoint, size: CGSize, quarterTurns: Int, scale: CGFloat) -> CGPoint {
        let (w, h) = (Double(size.width), Double(size.height))
        let q: (Double, Double)
        switch ((quarterTurns % 4) + 4) % 4 {
        case 1: q = (h - p.y, p.x)
        case 2: q = (w - p.x, h - p.y)
        case 3: q = (p.y, w - p.x)
        default: q = (p.x, p.y)
        }
        return CGPoint(x: q.0 * scale, y: q.1 * scale)
    }

    static func toView(_ o: CGPoint, size: CGSize, quarterTurns: Int, scale: CGFloat) -> ViewPoint {
        let (w, h) = (Double(size.width), Double(size.height))
        let (x, y) = (Double(o.x / max(scale, 0.0001)), Double(o.y / max(scale, 0.0001)))
        switch ((quarterTurns % 4) + 4) % 4 {
        case 1: return ViewPoint(x: y, y: h - x)
        case 2: return ViewPoint(x: w - x, y: h - y)
        case 3: return ViewPoint(x: w - y, y: x)
        default: return ViewPoint(x: x, y: y)
        }
    }

    static func toOverlay(_ r: ViewRect, size: CGSize, quarterTurns: Int, scale: CGFloat) -> CGRect {
        let a = toOverlay(ViewPoint(x: r.x, y: r.y), size: size, quarterTurns: quarterTurns, scale: scale)
        let b = toOverlay(ViewPoint(x: r.x + r.width, y: r.y + r.height), size: size, quarterTurns: quarterTurns, scale: scale)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    static func toView(_ r: CGRect, size: CGSize, quarterTurns: Int, scale: CGFloat) -> ViewRect {
        let a = toView(r.origin, size: size, quarterTurns: quarterTurns, scale: scale)
        let b = toView(CGPoint(x: r.maxX, y: r.maxY), size: size, quarterTurns: quarterTurns, scale: scale)
        return ViewRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// A screen-direction step (overlay points / zoom) as a view-space step.
    static func unrotate(dx: Double, dy: Double, quarterTurns: Int) -> (Double, Double) {
        switch ((quarterTurns % 4) + 4) % 4 {
        case 1: (dy, -dx)
        case 2: (-dx, -dy)
        case 3: (-dy, dx)
        default: (dx, dy)
        }
    }

    /// The box `r` resized by its handle `h` dragged by `d` (upstream `resized`); with `ratio`,
    /// a corner keeps the proportions.
    static func resized(_ r: CGRect, _ h: Handle, by d: CGSize, ratio: CGFloat?) -> CGRect {
        if h.x != 0, h.y != 0, let ratio, ratio.isFinite, ratio > 0 {
            let width = max(max(r.width + CGFloat(h.x) * d.width, (r.height + CGFloat(h.y) * d.height) * ratio), 4, 4 * ratio)
            let anchor = handlePoint(r, Handle(x: -h.x, y: -h.y))
            let other = CGPoint(x: anchor.x + CGFloat(h.x) * width, y: anchor.y + CGFloat(h.y) * width / ratio)
            return CGRect(x: min(anchor.x, other.x), y: min(anchor.y, other.y), width: abs(other.x - anchor.x), height: abs(other.y - anchor.y))
        }
        var (x0, y0, x1, y1) = (r.minX, r.minY, r.maxX, r.maxY)
        if h.x == -1 { x0 += d.width } else if h.x == 1 { x1 += d.width }
        if h.y == -1 { y0 += d.height } else if h.y == 1 { y1 += d.height }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }

    static func handlePoint(_ r: CGRect, _ h: Handle) -> CGPoint {
        CGPoint(x: h.x == -1 ? r.minX : h.x == 0 ? r.midX : r.maxX, y: h.y == -1 ? r.minY : h.y == 0 ? r.midY : r.maxY)
    }

    /// `to` held level or plumb with `last` (Shift while drawing lines and corners).
    static func held(_ last: CGPoint?, _ to: CGPoint, shift: Bool) -> CGPoint {
        guard shift, let last else { return to }
        return abs(to.x - last.x) >= abs(to.y - last.y) ? CGPoint(x: to.x, y: last.y) : CGPoint(x: last.x, y: to.y)
    }
}
