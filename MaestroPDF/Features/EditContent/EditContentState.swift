import AppKit
import Observation
import SwiftUI

/// A page of a document: what an Edit a PDF selection or draft belongs to.
struct EditPageKey: Hashable {
    let document: UInt64
    let page: Int
}

/// Added text being typed (upstream `TextDraft`): new (`index == nil`) or an added item retyped.
struct TextDraft: Equatable {
    var key: EditPageKey
    var index: UInt32?
    /// The box in view space; its height follows the text.
    var rect: EditRect
    var text: String
    var style: AddedTextStyle
    /// The selection in `text`, UTF-16 offsets.
    var selection: NSRange = NSRange(location: 0, length: 0)
}

/// A paragraph of existing text open in the inline editor (upstream `LineEditor`).
struct ParagraphDraft: Equatable {
    var key: EditPageKey
    var block: TextBlockInfo
    var text: String
    /// The look Format text shows and its starting point; the difference is what is sent.
    var look: AddedTextStyle
    var look0: AddedTextStyle
    var resource: String?
    var familyChosen = false
    var sizeChosen = false
    var underline = false
    var lineSpacing: Double = 0
    var charSpacing: Double = 0
    var scale: Double = 100
    var selection: NSRange = NSRange(location: 0, length: 0)
    /// What the selected runs (or the whole paragraph) are formatted with; `nil` fields are
    /// "Mixed" (upstream `selection_formatting`).
    var selectionLook: ParagraphSelectionLook?

    init(key: EditPageKey, block: TextBlockInfo) {
        self.key = key
        self.block = block
        text = block.text
        let look = AddedTextStyle(family: block.family, bold: block.bold, italic: block.italic, size: block.size, color: block.color, align: .left, charSpacing: 0, aligns: [])
        self.look = look
        look0 = look
    }

    var hasChanges: Bool {
        text != block.text || look != look0 || resource != nil || familyChosen || sizeChosen || underline || lineSpacing != 0 || charSpacing != 0 || scale != 100
    }

    /// What Format text changed, as the engine takes it (upstream `LineEditor::style`).
    var format: BlockFormat {
        var f = plainBlockFormat()
        f.resource = resource
        if look.family != look0.family || familyChosen || look.bold != look0.bold || look.italic != look0.italic {
            f.family = EditFamilyChoice(family: look.family, bold: look.bold, italic: look.italic)
        }
        if sizeChosen || look.size != look0.size { f.size = look.size }
        if look.color != look0.color { f.color = look.color }
        if look.align != look0.align { f.align = look.align }
        if underline { f.underline = true }
        if lineSpacing > 0 { f.lineSpacing = lineSpacing }
        if charSpacing != 0 { f.charSpacing = charSpacing }
        if scale != 100 { f.scale = scale }
        f.aligns = look.aligns
        if selection.length > 0 {
            f.rangeStart = UInt32(selection.location)
            f.rangeEnd = UInt32(selection.location + selection.length)
        }
        return f
    }
}

/// Crop mode for a page image (upstream `CropMode`): the box kept within the whole picture, in
/// view-space points (unzoomed).
struct CropSession {
    var key: EditPageKey
    var index: UInt32
    var keep: CGRect
    /// The whole picture, crop included.
    let frame: CGRect
    /// The box shown when crop mode began.
    let initial: CGRect
    let hasCrop: Bool
    /// A drag in progress: the grip (0–7, 8 inside) and the box when it started.
    var drag: (grip: Int, from: CGRect)?

    /// Remove Crop shows while there is a crop to take away.
    var canReset: Bool { hasCrop || !EditGeometry.same(keep, initial) }

    /// Remove Crop: back to the whole picture (applied with Done).
    var resetKeep: CGRect { hasCrop ? frame : initial }

    /// What Done applies (upstream `apply_crop_mode`): the whole picture removes the crop.
    var change: PageImageChange? {
        if EditGeometry.same(keep, frame, tolerance: 0.001) { return hasCrop ? .removeCrop : nil }
        if EditGeometry.same(keep, initial, tolerance: 0.001) { return nil }
        return .crop(rect: EditRect(x0: keep.minX, y0: keep.minY, x1: keep.maxX, y1: keep.maxY))
    }
}

/// Link Properties' working copy (upstream `LinkDraft`).
struct LinkDraft: Equatable {
    var key: EditPageKey
    var rect: EditRect
    /// `nil` for a new link.
    var index: UInt32?
    var preserveAction = false
    var web = true
    var url = "https://"
    /// 1-based.
    var target = 1
    var appearance = defaultEditLinkAppearance()
}

/// Page Range Options (shared by the marks dialogs). Pages are 1-based.
struct MarkPageRange: Equatable {
    enum Subset: String, CaseIterable, Identifiable {
        case all, even, odd
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: String(localized: "All pages in range")
            case .even: String(localized: "Even pages only")
            case .odd: String(localized: "Odd pages only")
            }
        }
    }

    var all = true
    var from = 1
    var to = Int.max
    var subset: Subset = .all

    /// The pages (0-based) the range selects in a document of `count` pages.
    func pages(_ count: Int) -> [Int] {
        let (a, b) = all ? (1, count) : (max(from, 1), min(to, count))
        guard a <= b else { return [] }
        return (a...b).filter { p in
            switch subset {
            case .all: true
            case .even: p % 2 == 0
            case .odd: p % 2 == 1
            }
        }.map { $0 - 1 }
    }
}

/// The marks dialogs' working copy (upstream `MarksDraft`), kept between openings.
struct MarksDraft {
    var kind: PageMarkKind = .headerFooter
    var hf = defaultHeaderFooter()
    var wm = defaultWatermark()
    var bg = defaultBackground()
    var range = MarkPageRange()
    var replace = false
    var focusedBox = 1
    var pageFormat = 0
    var dateFormat = 0
    var fit = true
    var useFile = false
    var file: URL?
    var filePage = 1
    var preview: Int?
}

/// Edit a PDF's working state: what is selected and being typed, across pages. One per app (the
/// shell's model belongs to the shell), keyed by document and page.
@MainActor
@Observable
final class EditContentState {
    static let shared = EditContentState()

    // Add content
    /// The style new text gets (Format text sets it while nothing is selected).
    var newTextStyle = defaultAddedTextStyle()
    var draft: TextDraft?
    /// The added item selected (page key, index among the page's added items).
    var selectedAdded: (key: EditPageKey, index: UInt32)?

    // Edit text & images
    var paragraph: ParagraphDraft?
    /// The page with the paragraph taken away, behind the editor.
    var paragraphBackground: CGImage?
    var selectedImage: (key: EditPageKey, index: UInt32)?

    // Mixed selection
    var objectsPage: EditPageKey?
    var objects: [EditObjectRef] = []

    // Links
    var selectedLink: (key: EditPageKey, index: UInt32)?
    var linkDraft: LinkDraft?

    // Marks
    var marks = MarksDraft()

    // Crop mode
    var crop: CropSession?

    /// The pasteboard's change count when added content was copied: Paste places the copy only
    /// while nothing newer is on the pasteboard.
    @ObservationIgnored var copiedChangeCount: Int?


    /// Per-page inventories, dropped whenever a document's revision changes.
    @ObservationIgnored private var cache: [String: Any] = [:]
    @ObservationIgnored private var keyMonitor: Any?

    private init() {}

    // MARK: Inventories

    private func cached<T>(_ name: String, _ tab: DocumentTab, _ page: Int, _ load: () -> T) -> T {
        let key = "\(name)|\(tab.id)|\(tab.revision)|\(page)"
        if let value = cache[key] as? T { return value }
        if cache.count > 400 { cache.removeAll() }
        let value = load()
        cache[key] = value
        return value
    }

    func addedItems(_ tab: DocumentTab, engine: Engine, page: Int) -> [AddedItem] {
        cached("added", tab, page) { (try? engine.addedItems(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func textBlocks(_ tab: DocumentTab, engine: Engine, page: Int) -> [TextBlockInfo] {
        cached("blocks", tab, page) { (try? engine.textBlocks(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func pageImages(_ tab: DocumentTab, engine: Engine, page: Int) -> [PageImageInfo] {
        cached("images", tab, page) { (try? engine.pageImageList(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func links(_ tab: DocumentTab, engine: Engine, page: Int) -> [EditLinkInfo] {
        cached("links", tab, page) { (try? engine.editPageLinks(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func editableObjects(_ tab: DocumentTab, engine: Engine, page: Int) -> [EditableObjectInfo] {
        cached("objects", tab, page) { (try? engine.editableObjects(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func sourceFonts(_ tab: DocumentTab, engine: Engine, page: Int) -> [EditSourceFont] {
        cached("fonts", tab, page) { (try? engine.pageTextFonts(document: tab.id, page: UInt32(page))) ?? [] }
    }

    func marksPresent(_ tab: DocumentTab, engine: Engine) -> [PageMarkKind] {
        cached("marks", tab, -1) { (try? engine.pageMarks(document: tab.id)) ?? [] }
    }

    // MARK: Selection

    /// Drop selections and drafts (a tool change, Esc).
    func clearSelection() {
        crop = nil
        selectedAdded = nil
        selectedImage = nil
        selectedLink = nil
        objects = []
        objectsPage = nil
    }

    var objectCount: Int { objects.count }

    /// The added item that is selected, from the inventory.
    func selectedAddedItem(_ tab: DocumentTab, engine: Engine) -> AddedItem? {
        guard let s = selectedAdded, s.key.document == tab.id else { return nil }
        return addedItems(tab, engine: engine, page: s.key.page).first { $0.index == s.index }
    }

    // MARK: Committing text

    /// Finish the text being typed: new text is added, retyped text updated, emptied text removed.
    func finishDraft(_ model: AppModel) {
        guard let d = draft else { return }
        draft = nil
        guard let tab = model.tab(d.key.document) else { return }
        if d.index == nil, d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        if addedTextUndrawable(text: d.text, style: d.style) != nil {
            // Text the standard fonts can't draw stays in the box until it is corrected.
            draft = d
            return
        }
        let count = addedItems(tab, engine: model.engine, page: d.key.page).count
        model.applyEdit(tab) {
            if let index = d.index {
                return try model.engine.updateAddedText(document: tab.id, page: UInt32(d.key.page), index: index, text: d.text, style: d.style)
            }
            return try model.engine.addText(document: tab.id, page: UInt32(d.key.page), rect: d.rect, text: d.text, style: d.style)
        }
        if d.index == nil { selectedAdded = (d.key, UInt32(count)) } else if let i = d.index { selectedAdded = (d.key, i) }
    }

    func discardDraft() {
        if let d = draft, let i = d.index { selectedAdded = (d.key, i) }
        draft = nil
    }

    /// Format text changed while added text is typed: the box takes the style at once; text
    /// already on the page is updated with what has been typed (upstream `restyle_draft`).
    func restyleDraft(_ style: AddedTextStyle, model: AppModel) {
        guard var d = draft else { return }
        d.style = style
        newTextStyle = style
        draft = d
        guard let index = d.index, !d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, addedTextUndrawable(text: d.text, style: style) == nil,
              let tab = model.tab(d.key.document) else { return }
        model.applyEdit(tab) {
            try model.engine.updateAddedText(document: tab.id, page: UInt32(d.key.page), index: index, text: d.text, style: style)
        }
    }

    // MARK: Paragraphs

    func openParagraph(_ block: TextBlockInfo, key: EditPageKey, model: AppModel) {
        finishDraft(model)
        applyParagraph(model)
        clearSelection()
        paragraph = ParagraphDraft(key: key, block: block)
        syncSelectionLook(model)
        loadParagraphBackground(model)
    }

    /// The open paragraph's selection moved: Format text shows what the selected runs share
    /// (upstream `selection_formatting` and `sync_selection_look`). Asked only when a selection
    /// starts, changes or ends, so typing doesn't reach the engine on every key.
    func paragraphSelectionChanged(_ range: NSRange, model: AppModel) {
        guard var p = paragraph, p.selection != range else { return }
        let was = p.selection
        p.selection = range
        paragraph = p
        if range.length > 0 || was.length > 0 { syncSelectionLook(model) }
    }

    func syncSelectionLook(_ model: AppModel) {
        guard var p = paragraph else { return }
        let start = UInt32(max(p.selection.location, 0)), end = UInt32(max(p.selection.location + p.selection.length, 0))
        guard let sel = try? model.engine.paragraphSelectionLook(document: p.key.document, page: UInt32(p.key.page), block: p.block.index, text: p.text, start: start, end: end) else { return }
        p.selectionLook = sel
        // The look and its starting point both follow, so nothing counts as changed.
        if !p.sizeChosen {
            if let size = sel.size { p.look.size = size; p.look0.size = size } else { p.look0.size = p.look.size }
        }
        if !p.familyChosen, p.resource == nil, let f = sel.family { p.look.family = f; p.look0.family = f }
        p.look.bold = sel.bold ?? false
        p.look0.bold = p.look.bold
        p.look.italic = sel.italic ?? false
        p.look0.italic = p.look.italic
        if let c = sel.color { p.look.color = c; p.look0.color = c }
        paragraph = p
    }

    /// Apply the open paragraph's text and formatting (one change) and close it.
    func applyParagraph(_ model: AppModel) {
        guard let p = paragraph else { return }
        paragraph = nil
        paragraphBackground = nil
        guard p.hasChanges, let tab = model.tab(p.key.document) else { return }
        model.applyEdit(tab) {
            try model.engine.editTextBlock(document: tab.id, page: UInt32(p.key.page), block: p.block.index, text: p.text, format: p.format)
        }
    }

    func cancelParagraph() {
        paragraph = nil
        paragraphBackground = nil
    }

    /// Format text changed for the open paragraph: applied at once, and the paragraph stays open.
    func formatParagraph(_ edit: (inout ParagraphDraft) -> Void, model: AppModel) {
        guard var p = paragraph, let tab = model.tab(p.key.document) else { return }
        edit(&p)
        let format = p.format
        let text = p.text
        model.applyEdit(tab) {
            try model.engine.editTextBlock(document: tab.id, page: UInt32(p.key.page), block: p.block.index, text: text, format: format)
        }
        // The paragraph now has it: the starting point moves along.
        let blocks = textBlocks(tab, engine: model.engine, page: p.key.page)
        if let block = blocks.first(where: { $0.index == p.block.index }) ?? blocks.first(where: { $0.text == text }) {
            var next = ParagraphDraft(key: p.key, block: block)
            next.look = p.look
            next.look0 = p.look
            next.text = block.text
            // Given back while the text is the same, so a second choice reaches the same runs.
            if block.text == text { next.selection = p.selection }
            paragraph = next
            syncSelectionLook(model)
        } else {
            paragraph = nil
        }
        loadParagraphBackground(model)
    }

    private func loadParagraphBackground(_ model: AppModel) {
        guard let p = paragraph else { return }
        let engine = model.engine
        let scale = Float(2)
        Task {
            let image = await Task.detached { () -> CGImage? in
                guard let r = try? engine.textEditBackground(document: p.key.document, page: UInt32(p.key.page), block: p.block.index, scale: scale) else { return nil }
                return PageRenderer.makeImage(r)
            }.value
            if self.paragraph?.key == p.key, self.paragraph?.block.index == p.block.index { self.paragraphBackground = image }
        }
    }

    // MARK: Keys

    /// Delete, Esc and the arrow keys for the canvas selection while an Edit tool is in use. Keys
    /// typed into a text field go to the field.
    func installKeyMonitor(_ model: AppModel) {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak model] event in
            guard let self, let model else { return event }
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { self.handleKey(e, model: model) }
            return handled ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent, model: AppModel) -> Bool {
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSText || responder is NSTextView { return false }
        guard NSApp.keyWindow?.attachedSheet == nil, model.activeDialog == nil, let tab = model.activeTab else { return false }
        let tool = model.quickTool
        guard tool == .editText || tool == .addText || tool == .link || (tool == .select && EditContent.panelOpen(model)) else { return false }
        let shift = event.modifierFlags.contains(.shift)
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            // ⌘C / ⌘X / ⌘V for the canvas selection (upstream `clipboard_keys`).
            switch chars {
            case "c": return copySelection(tab, model: model, cut: false)
            case "x": return copySelection(tab, model: model, cut: true)
            case "v": return paste(tab, model: model)
            default: return false
            }
        }
        if let c = crop, c.key.document == tab.id {
            switch event.keyCode {
            case 36, 76: // Return, Enter: apply the crop
                applyCrop(model)
                return true
            case 53: // Esc: leave crop mode
                crop = nil
                return true
            case 51, 117: // the picture being cropped isn't deleted
                return true
            default:
                return false
            }
        }
        switch event.keyCode {
        case 51, 117: // Delete, Forward Delete
            return deleteSelection(tab, model: model)
        case 53: // Esc
            if draft != nil { discardDraft(); return true }
            if paragraph != nil { cancelParagraph(); return true }
            let had = selectedAdded != nil || selectedImage != nil || selectedLink != nil || !objects.isEmpty
            clearSelection()
            return had
        case 123, 124, 125, 126: // arrows
            guard !objects.isEmpty, let page = objectsPage else { return false }
            let step: Double = shift ? 10 : 1
            let (dx, dy): (Double, Double) = switch event.keyCode {
            case 123: (-step, 0)
            case 124: (step, 0)
            case 125: (0, step)
            default: (0, -step)
            }
            moveObjects(tab, page: page, dx: dx, dy: dy, model: model)
            return true
        default:
            return false
        }
    }

    @discardableResult
    func deleteSelection(_ tab: DocumentTab, model: AppModel) -> Bool {
        if !objects.isEmpty, let page = objectsPage, page.document == tab.id {
            let list = objects
            clearSelection()
            model.applyEdit(tab) { try model.engine.deleteObjects(document: tab.id, page: UInt32(page.page), objects: list) }
            return true
        }
        if let s = selectedAdded, s.key.document == tab.id {
            selectedAdded = nil
            model.applyEdit(tab) { try model.engine.deleteAdded(document: tab.id, page: UInt32(s.key.page), index: s.index) }
            return true
        }
        if let s = selectedImage, s.key.document == tab.id {
            selectedImage = nil
            model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: UInt32(s.key.page), index: s.index, change: .delete) }
            return true
        }
        if let s = selectedLink, s.key.document == tab.id, model.quickTool == .link {
            selectedLink = nil
            model.applyEdit(tab) { try model.engine.deleteLink(document: tab.id, page: UInt32(s.key.page), index: s.index) }
            return true
        }
        return false
    }

    // MARK: Clipboard

    /// Something on the canvas Copy and Cut take: a selected added item or page image.
    func hasCopyableSelection(_ tab: DocumentTab) -> Bool {
        (selectedAdded?.key.document == tab.id) || (selectedImage?.key.document == tab.id)
    }

    /// ⌘C / ⌘X: the selected added item (kept for Paste, its text or picture also on the
    /// pasteboard), or the selected page image's pixels. `false` when nothing here is selected.
    @discardableResult
    func copySelection(_ tab: DocumentTab, model: AppModel, cut: Bool) -> Bool {
        if let s = selectedAdded, s.key.document == tab.id {
            do {
                try model.engine.copyAdded(document: tab.id, page: UInt32(s.key.page), index: s.index)
            } catch {
                model.errorMessage = error.localizedDescription
                return true
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            if let item = addedItems(tab, engine: model.engine, page: s.key.page).first(where: { $0.index == s.index }), let text = item.text {
                pb.setString(text, forType: .string)
            }
            copiedChangeCount = pb.changeCount
            if cut {
                selectedAdded = nil
                model.applyEdit(tab) { try model.engine.deleteAdded(document: tab.id, page: UInt32(s.key.page), index: s.index) }
            }
            return true
        }
        if let s = selectedImage, s.key.document == tab.id {
            if EditContent.copyPageImage(model, page: s.key.page, index: s.index) {
                copiedChangeCount = nil
                forgetCopiedContent()
                if cut {
                    selectedImage = nil
                    model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: UInt32(s.key.page), index: s.index, change: .delete) }
                }
            }
            return true
        }
        return false
    }

    /// Whether ⌘V has something for the canvas: copied added content still on top of the
    /// pasteboard, or an image.
    func canPaste() -> Bool {
        let pb = NSPasteboard.general
        if hasCopiedContent(), copiedChangeCount == pb.changeCount { return true }
        return pb.canReadObject(forClasses: [NSImage.self], options: nil) && pb.string(forType: .string) == nil
    }

    /// ⌘V: copied added content onto the selection's page (or the current page), selected once
    /// it lands; else a pasteboard image, fitted to 80 % of the page. Text on the pasteboard is
    /// left to whatever takes text.
    @discardableResult
    func paste(_ tab: DocumentTab, model: AppModel, page: Int? = nil) -> Bool {
        let pb = NSPasteboard.general
        let target = page ?? selectedAdded.map(\.key.page) ?? selectedImage.map(\.key.page) ?? tab.currentPage
        if hasCopiedContent(), copiedChangeCount == pb.changeCount {
            finishDraft(model)
            applyParagraph(model)
            model.applyEdit(tab) { try model.engine.pasteAdded(document: tab.id, page: UInt32(target)) }
            let count = addedItems(tab, engine: model.engine, page: target).count
            clearSelection()
            if count > 0 { selectedAdded = (EditPageKey(document: tab.id, page: target), UInt32(count - 1)) }
            return true
        }
        guard pb.string(forType: .string) == nil, pb.canReadObject(forClasses: [NSImage.self], options: nil) else { return false }
        return EditContent.pasteImage(model, tab: tab, page: target)
    }

    // MARK: Crop

    /// Done (or Enter) in crop mode: the picture keeps the box (or all of itself again).
    func applyCrop(_ model: AppModel) {
        guard let c = crop else { return }
        crop = nil
        guard let change = c.change, let tab = model.tab(c.key.document) else { return }
        model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: UInt32(c.key.page), index: c.index, change: change) }
    }

    func moveObjects(_ tab: DocumentTab, page: EditPageKey, dx: Double, dy: Double, model: AppModel) {
        let list = objects
        guard !list.isEmpty else { return }
        if list.count > Int(maxMoveObjects()) {
            model.toast(String(localized: "Select at most 1000 objects at a time."))
            return
        }
        do {
            tab.update(try model.engine.moveObjects(document: tab.id, page: UInt32(page.page), objects: list, dx: dx, dy: dy))
            model.refreshCommands()
            // The same objects, where they are now.
            let now = editableObjects(tab, engine: model.engine, page: page.page).map(\.object)
            objects = list.filter { now.contains($0) }
        } catch {
            model.toast(String(localized: "These objects could not be moved. Select them again and try a smaller move."))
        }
    }
}

extension EditRect {
    /// The rectangle on a page view drawn at `scale` view points per PDF point.
    func scaled(_ scale: CGFloat) -> CGRect {
        CGRect(x: CGFloat(x0) * scale, y: CGFloat(y0) * scale, width: CGFloat(x1 - x0) * scale, height: CGFloat(y1 - y0) * scale)
    }

    init(_ r: CGRect, scale: CGFloat) {
        let s = max(scale, 0.0001)
        self.init(x0: Double(r.minX / s), y0: Double(r.minY / s), x1: Double(r.maxX / s), y1: Double(r.maxY / s))
    }
}

extension EditColor {
    var color: Color { Color(.sRGB, red: r, green: g, blue: b) }

    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(r: Double(ns.redComponent), g: Double(ns.greenComponent), b: Double(ns.blueComponent))
    }
}

extension EditFontFamily {
    var title: String {
        switch self {
        case .helvetica: "Helvetica"
        case .times: "Times"
        case .courier: "Courier"
        }
    }

    static let all: [EditFontFamily] = [.helvetica, .times, .courier]

    /// The macOS face that previews the family.
    func nsFont(size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        let name: String = switch self {
        case .helvetica: "Helvetica"
        case .times: "Times New Roman"
        case .courier: "Courier"
        }
        var font = NSFont(name: name, size: size) ?? .systemFont(ofSize: size)
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        if !traits.isEmpty { font = NSFontManager.shared.convert(font, toHaveTrait: traits) }
        return font
    }
}

/// The comment swatches upstream offers for text and link colours.
enum EditSwatches {
    static let all: [(name: String, color: EditColor)] = [
        (String(localized: "Yellow"), EditColor(r: 1, g: 0.94, b: 0)),
        (String(localized: "Orange"), EditColor(r: 1, g: 0.54, b: 0)),
        (String(localized: "Red"), EditColor(r: 0.89, g: 0.13, b: 0.13)),
        (String(localized: "Pink"), EditColor(r: 1, g: 0.37, b: 0.64)),
        (String(localized: "Purple"), EditColor(r: 0.54, g: 0.25, b: 0.82)),
        (String(localized: "Blue"), EditColor(r: 0, g: 0.47, b: 0.84)),
        (String(localized: "Light blue"), EditColor(r: 0.36, g: 0.75, b: 0.98)),
        (String(localized: "Green"), EditColor(r: 0.18, g: 0.62, b: 0.36)),
        (String(localized: "Gray"), EditColor(r: 0.5, g: 0.5, b: 0.5)),
        (String(localized: "Black"), EditColor(r: 0, g: 0, b: 0)),
    ]
}

/// The warning for text the standard fonts can't draw (upstream `undrawable_message`).
func undrawableMessage(_ c: String) -> String {
    let code = c.unicodeScalars.first.map { String(format: "U+%04X", $0.value) } ?? ""
    return String(localized: "The PDF text fonts can’t draw “\(c)” (\(code)). Choose supported text.")
}
