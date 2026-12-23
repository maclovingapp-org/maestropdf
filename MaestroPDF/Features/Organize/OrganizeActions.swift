import AppKit
import Foundation
import UniformTypeIdentifiers

/// The page operations behind the page.* commands, the Organize panel and the grid (upstream
/// `run_page_command`, `workflows/files.rs`, `editing.rs` copy/paste).
@MainActor
enum Organize {
    static var store: OrganizeStore { OrganizeStore.shared }

    // MARK: Selection

    /// Pages an organize command acts on: the selection, or the current page.
    static func targets(_ tab: DocumentTab) -> [Int] {
        tab.selectedPages.isEmpty ? [tab.currentPage] : tab.selectedPages.sorted()
    }

    /// Select `pages`; the first becomes the current page.
    static func select(_ tab: DocumentTab, _ pages: [Int]) {
        tab.selectedPages = Set(pages.filter { $0 >= 0 && $0 < tab.pageCount })
        if let first = tab.selectedPages.min() { tab.currentPage = first }
    }

    /// A click on page `i`: ⇧ selects the range from the anchor (or the current page), ⌘ toggles,
    /// a plain click selects only it (upstream `click_page`).
    static func click(_ tab: DocumentTab, page i: Int, shift: Bool, command: Bool) {
        guard i >= 0, i < tab.pageCount else { return }
        if shift {
            let a = store.anchors[tab.id] ?? tab.currentPage
            tab.selectedPages = Set(min(a, i)...max(a, i))
        } else if command {
            if tab.selectedPages.contains(i) { tab.selectedPages.remove(i) } else { tab.selectedPages.insert(i) }
            store.anchors[tab.id] = i
        } else {
            tab.selectedPages = [i]
            store.anchors[tab.id] = i
        }
    }

    static func clearSelection(_ tab: DocumentTab) {
        tab.selectedPages.removeAll()
    }

    /// The pages of the document picked by kind (the Select pages menu, Rotate Pages filters).
    static func filtered(_ model: AppModel, _ tab: DocumentTab, parity: PageParityFilter, orientation: PageOrientationFilter, among pages: [Int]? = nil) -> [Int] {
        let base = (pages ?? Array(0..<tab.pageCount)).map { UInt32($0) }
        return ((try? model.engine.filterPages(document: tab.id, pages: base, parity: parity, orientation: orientation)) ?? []).map { Int($0) }
    }

    // MARK: Opening and closing the grid

    /// Open Organize pages on the page being read: a selection that leaves it out is dropped and
    /// the grid scrolls to it (upstream `open_organize`).
    static func open(_ model: AppModel) {
        model.selectTool("organize")
        guard let tab = model.activeTab else { return }
        if !tab.selectedPages.isEmpty, !tab.selectedPages.contains(tab.currentPage) {
            tab.selectedPages.removeAll()
            store.anchors[tab.id] = tab.currentPage
        }
        store.reveal = tab.currentPage
    }

    /// Close Organize and show the panel of the workspace it was opened from.
    static func close(_ model: AppModel) {
        guard model.leftPanel == .organize else { return }
        model.leftPanel = model.mode.leftPanel
    }

    // MARK: Edits

    /// Apply an edit to the active document, report a refusal as upstream does (a notice), and
    /// keep the pages acted on selected where they now are.
    @discardableResult
    static func apply(_ model: AppModel, _ tab: DocumentTab, select after: ((DocumentTab) -> Void)? = nil, _ edit: () throws -> DocumentSummary) -> Bool {
        do {
            let summary = try edit()
            tab.update(summary)
            let last = tab.pageCount - 1
            tab.selectedPages = tab.selectedPages.filter { $0 <= last }
            if let a = store.anchors[tab.id], a > last { store.anchors[tab.id] = nil }
            after?(tab)
            model.refreshCommands()
            return true
        } catch {
            model.toast(error.organizeMessage)
            return false
        }
    }

    static func rotate(_ model: AppModel, pages: [Int]? = nil, degrees: Int64) {
        guard let tab = model.activeTab else { return }
        let pages = pages ?? targets(tab)
        apply(model, tab) { try model.engine.rotatePages(document: tab.id, pages: pages.pageIndices, degrees: degrees) }
    }

    static func delete(_ model: AppModel, pages: [Int]? = nil) {
        guard let tab = model.activeTab else { return }
        let pages = pages ?? targets(tab)
        apply(model, tab, select: { select($0, []) }) { try model.engine.deletePages(document: tab.id, pages: pages.pageIndices) }
    }

    /// Move `pages` so the first lands at `to` (positions counted without them).
    static func move(_ model: AppModel, pages: [Int], to: Int) {
        guard let tab = model.activeTab else { return }
        let n = Set(pages).count
        apply(model, tab, select: { t in
            let at = min(to, t.pageCount - n)
            select(t, Array(at..<at + n))
        }) { try model.engine.movePages(document: tab.id, pages: pages.pageIndices, to: UInt32(max(0, to))) }
    }

    static func duplicate(_ model: AppModel, pages: [Int]? = nil, at: Int? = nil) {
        guard let tab = model.activeTab else { return }
        let pages = pages ?? targets(tab)
        let n = Set(pages).count
        apply(model, tab, select: { t in
            guard let at else { return }
            let start = min(at, max(0, t.pageCount - n))
            select(t, Array(start..<start + n))
        }) { try model.engine.duplicatePages(document: tab.id, pages: pages.pageIndices, at: at.map { UInt32($0) }) }
    }

    /// Two or more selected pages reverse among themselves; otherwise the whole document.
    static func reverse(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let t = targets(tab)
        let pages = t.count >= 2 ? t : Array(0..<tab.pageCount)
        apply(model, tab) { try model.engine.reversePages(document: tab.id, pages: pages.pageIndices) }
    }

    /// A blank page after the selection, the size of its last page's crop box.
    static func insertBlank(_ model: AppModel) {
        guard let tab = model.activeTab, let last = targets(tab).last else { return }
        apply(model, tab, select: { select($0, [min(last + 1, $0.pageCount - 1)]) }) {
            try model.engine.insertBlankPage(document: tab.id, after: UInt32(last))
        }
    }

    // MARK: Insert and replace from files

    /// Insert pages from a file… (several files, PDFs, images or text) at the grid gap `at`, else
    /// after the selection.
    static func insertFromFile(_ model: AppModel, at: Int? = nil) {
        guard model.activeTab != nil else {
            model.toast(String(localized: "Open a document first"))
            return
        }
        store.insertAt = at
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf, .image, .plainText]
        panel.message = String(localized: "PDF, images and text")
        guard panel.runModal() == .OK else {
            store.insertAt = nil
            return
        }
        insert(model, files: panel.urls)
    }

    /// Insert `files` at the chosen gap, or after the selection (or the current page); then select
    /// the new pages.
    static func insert(_ model: AppModel, files: [URL], at gap: Int? = nil) {
        guard let tab = model.activeTab else { return }
        let after = (targets(tab).last ?? -1) + 1
        let at = gap ?? store.insertAt ?? after
        store.insertAt = nil
        do {
            let out = try model.engine.insertPagesFromFiles(document: tab.id, paths: files.map(\.path), at: UInt32(max(0, at)))
            tab.update(out.summary)
            if out.count > 0 { select(tab, Array(Int(out.first)..<Int(out.first + out.count))) }
            out.errors.forEach { model.toast($0) }
            model.refreshCommands()
        } catch {
            model.toast(error.organizeMessage)
        }
    }

    /// Replace pages…: choose the PDF, then the Replace Pages dialog for the selection.
    static func replaceFromFile(_ model: AppModel) {
        guard let tab = model.activeTab else {
            model.toast(String(localized: "Open a document first"))
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let count: UInt32
        do {
            count = try model.engine.pageCountOfFile(document: tab.id, path: url.path)
        } catch {
            model.toast(String(localized: "Couldn’t use \(url.lastPathComponent): \(error.organizeMessage)"))
            return
        }
        let pages = targets(tab)
        store.replace = ReplaceDraft(
            document: tab.id, generation: (try? model.engine.editGeneration(document: tab.id)) ?? 0, path: url.path,
            name: url.lastPathComponent, sourcePages: Int(count), from: (pages.first ?? 0) + 1, to: (pages.last ?? 0) + 1, pages: pages)
        model.activeDialog = OrganizeDialog.replace
    }

    /// Replace Pages ▸ OK: only on the document the dialog was opened on, unchanged since.
    static func finishReplace(_ model: AppModel) {
        guard let d = store.replace else { return }
        store.replace = nil
        guard let tab = model.activeTab, tab.id == d.document, (try? model.engine.editGeneration(document: tab.id)) == d.generation else { return }
        let pages = d.rangeEdited ? Array((d.from - 1)..<d.to) : d.pages
        let source = Array((d.sourceFrom - 1)..<(d.sourceFrom - 1 + pages.count))
        apply(model, tab) { try model.engine.replacePages(document: tab.id, pages: pages.pageIndices, path: d.path, sourcePages: source.pageIndices) }
    }

    // MARK: Copy and paste pages

    static func copy(_ model: AppModel, cut: Bool) {
        guard let tab = model.activeTab else { return }
        let pages = targets(tab)
        do {
            let clip = try model.engine.copyPages(document: tab.id, pages: pages.pageIndices, cut: cut)
            store.clip = clip
            if cut {
                tab.update(try model.engine.summary(document: tab.id))
                select(tab, [])
                model.refreshCommands()
            }
            let what = pages.count == 1 ? String(localized: "1 page") : String(localized: "\(pages.count) pages")
            model.toast(cut ? String(localized: "Cut \(what)") : String(localized: "Copied \(what)"))
        } catch {
            model.toast(error.organizeMessage)
        }
    }

    /// Paste the copied pages after the selection (or the current page) and select them.
    static func paste(_ model: AppModel) {
        guard let clip = store.clip else {
            model.toast(String(localized: "Copy or cut pages first"))
            return
        }
        guard let tab = model.activeTab else { return }
        let at = (targets(tab).max() ?? -1) + 1
        let count = Int(clip.pageCount())
        apply(model, tab, select: { select($0, Array(at..<at + count)) }) {
            try model.engine.pastePages(document: tab.id, clip: clip, at: UInt32(at))
        }
    }

    // MARK: Opening dialogs

    static func openExtract(_ model: AppModel) {
        store.extract.name = model.activeTab.map { stripPDF($0.title) } ?? ""
        store.extract.pages = ""
        model.activeDialog = OrganizeDialog.extract
    }

    static func openSplit(_ model: AppModel, beforeSelected: Bool = false) {
        if beforeSelected { store.split.mode = .selection }
        model.activeDialog = OrganizeDialog.split
    }

    static func openRotate(_ model: AppModel) {
        if let tab = model.activeTab {
            store.rotate.to = tab.pageCount
            store.rotate.which = tab.selectedPages.isEmpty ? .all : .selection
        }
        model.activeDialog = OrganizeDialog.rotate
    }

    static func openNumber(_ model: AppModel) {
        if let tab = model.activeTab {
            let pages = targets(tab)
            store.number.from = (pages.min() ?? 0) + 1
            store.number.to = (pages.max() ?? 0) + 1
        }
        model.activeDialog = OrganizeDialog.number
    }

    static func openPageProperties(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let pages = targets(tab)
        let orders = (try? model.engine.tabOrders(document: tab.id)) ?? []
        let theirs = pages.map { orders.indices.contains($0) ? orders[$0] : nil }
        let first = theirs.first ?? nil
        let before = theirs.allSatisfy { $0 == first } ? first : nil
        store.pageProps = PagePropsDraft(
            document: tab.id, generation: (try? model.engine.editGeneration(document: tab.id)) ?? 0, pages: pages, before: before, tabOrder: before)
        model.activeDialog = OrganizeDialog.pageProperties
    }

    static func openBoxes(_ model: AppModel) {
        store.boxes.seeded = nil
        model.activeDialog = OrganizeDialog.boxes
    }

    /// Crop pages: the Crop tool on the document (Organize closes).
    static func startCrop(_ model: AppModel) {
        model.quickTool = .crop
        close(model)
        model.toast(String(localized: "Drag a rectangle on a page to crop it; double-click a page for Set Page Boxes"))
    }

    // MARK: Writing files

    /// Ask for a folder to write files into.
    static func chooseFolder(title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = title
        panel.prompt = String(localized: "Choose")
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func wroteMessage(_ written: WrittenFiles) -> String {
        let folder = FileManager.default.displayName(atPath: written.directory)
        return written.count == 1
            ? String(localized: "Saved 1 file in “\(folder)”")
            : String(localized: "Saved \(written.count) files in “\(folder)”")
    }

    /// Show a document the engine just opened (an extract) as a new tab.
    static func showNewDocument(_ model: AppModel, _ summary: DocumentSummary) {
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
    }

    static func stripPDF(_ name: String) -> String {
        name.lowercased().hasSuffix(".pdf") ? String(name.dropLast(4)) : name
    }
}

/// The dialog keys this area registers (`AppModel.activeDialog`).
enum OrganizeDialog {
    static let rotate = "page.rotate_dialog"
    static let extract = "page.extract"
    static let split = "page.split"
    static let replace = "page.replace"
    static let number = "page.number"
    static let pageProperties = "page.properties"
    static let boxes = "page.boxes"
}

extension Array where Element == Int {
    var pageIndices: [UInt32] { compactMap { $0 >= 0 ? UInt32($0) : nil } }
}
