import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Edit text and images, add text/image/link, header and footer, watermark, background, Bates, attachments.

extension CommandRouter {
    static func registerEditContentCommands(_ r: CommandRouter) {
        let state = EditContentState.shared

        // Add content
        r.on("edit.text") { m in
            m.quickTool = .addText
            EditContent.revealEditPanel(m)
            state.installKeyMonitor(m)
        }
        r.on("edit.edit_text") { m in
            m.quickTool = .editText
            EditContent.revealEditPanel(m)
            state.installKeyMonitor(m)
            m.toast(String(localized: "Click text or an image to edit it"))
        }
        r.on("edit.image") { m in EditContent.addImageDialog(m) }
        r.on("edit.link") { m in
            m.quickTool = .link
            state.installKeyMonitor(m)
            m.toast(String(localized: "Drag a rectangle to create a link; double-click a link to edit it"))
        }
        r.on("edit.links_from_urls") { m in EditContent.linksFromURLs(m) }
        r.on("edit.remove_links") { m in EditContent.removeAllLinks(m) }
        r.on("edit.attach") { m in EditContent.attachFileDialog(m) }

        // Page marks
        for (prefix, kind) in [("edit.header_footer", PageMarkKind.headerFooter), ("edit.watermark", .watermark), ("edit.background", .background)] {
            r.on(prefix) { m in EditContent.openMarks(m, kind: kind, replace: false) }
            r.on("\(prefix).update") { m in EditContent.openMarks(m, kind: kind, replace: true) }
            r.on("\(prefix).remove") { m in
                guard let tab = m.activeTab else { return }
                m.applyEdit(tab) { try m.engine.removeMarks(document: tab.id, kind: kind) }
            }
        }
        r.on("edit.bates") { m in
            // Bates numbering ▸ Add: the header & footer dialog with a Bates number in the
            // bottom-right box (6 digits from 1), ready to edit.
            var d = state.marks
            d.replace = false
            if d.hf.text.allSatisfy({ !$0.contains("<<Bates") }), d.hf.text.count > 5 { d.hf.text[5] = "<<Bates Number#6#1##>>" }
            d.focusedBox = 5
            d.preview = nil
            d.kind = .headerFooter
            state.marks = d
            m.activeDialog = EditContent.marksDialog
        }

        // Edit ▸ Copy while added content or a page image is selected on the canvas (⌘C, ⌘X and
        // ⌘V themselves go through the key monitor, before the menus see them).
        let canvasSelection: CommandRouter.Condition = { m in
            guard let tab = m.activeTab, EditContent.editsContent(m), !TextEditing.isEditing else { return false }
            return state.hasCopyableSelection(tab)
        }
        r.on("edit.copy", when: canvasSelection) { m in
            if let tab = m.activeTab { state.copySelection(tab, model: m, cut: false) }
        }
        r.on("edit.cut", when: canvasSelection) { m in
            if let tab = m.activeTab { state.copySelection(tab, model: m, cut: true) }
        }
        r.on("edit.paste", when: { m in EditContent.editsContent(m) && !TextEditing.isEditing && state.canPaste() }) { m in
            if let tab = m.activeTab { state.paste(tab, model: m) }
        }
        r.onTabClose { id in
            if state.draft?.key.document == id { state.draft = nil }
            if state.paragraph?.key.document == id { state.cancelParagraph() }
            if state.selectedAdded?.key.document == id || state.selectedImage?.key.document == id || state.selectedLink?.key.document == id
                || state.objectsPage?.document == id || state.crop?.key.document == id {
                state.clearSelection()
            }
        }

        r.toolPanel("edit") { AnyView(EditPanel()) }
        r.dialog(EditContent.marksDialog) { AnyView(MarksSheet()) }
        r.dialog(EditContent.linkDialog) { AnyView(LinkPropertiesSheet()) }
        r.pageOverlay("edit_content") { ctx in AnyView(EditContentOverlay(context: ctx)) }

        // The floating toolbar's "Edit text & images" (in Edit mode, or while it is on).
        HotbarRegistry.add("edit_content") { m in
            #if DEBUG
            EditContent.debugLaunch(m)
            #endif
            guard m.mode == .edit || m.quickTool == .editText else { return [] }
            return [HotbarItem(id: "edit_text", symbol: Symbols.name(for: "text-cursor-input"), help: String(localized: "Edit text & images"), isActive: m.quickTool == .editText) {
                if m.quickTool == .editText {
                    EditContent.putDownEditText(m)
                } else {
                    m.quickTool = .editText
                    state.installKeyMonitor(m)
                }
            }]
        }
    }
}

/// Edit a PDF's app-side actions (upstream `content_ui`, `link_ui`, `files`).
@MainActor
enum EditContent {
    static let marksDialog = "edit.marks"
    static let linkDialog = "edit.link_properties"

    #if DEBUG
    private static var debugDone = false
    /// DEBUG automation for screenshots: `--edit-ui <mode>` opens Edit mode once a document shows
    /// (`edit`, `add-text`, `marks`, `link`, `select-image`).
    static func debugLaunch(_ m: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard !debugDone, let i = args.firstIndex(of: "--edit-ui"), args.indices.contains(i + 1), let tab = m.activeTab else { return }
        debugDone = true
        let what = args[i + 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            m.switchMode(.edit)
            let state = EditContentState.shared
            if let r = args.firstIndex(of: "--edit-rotate"), args.indices.contains(r + 1), let turns = Int(args[r + 1]) { tab.viewRotation = EditGeometry.turns(turns) }
            switch what {
            case "image", "crop", "knob":
                m.quickTool = .editText
                state.installKeyMonitor(m)
                guard let page = (0..<tab.pageCount).first(where: { !state.pageImages(tab, engine: m.engine, page: $0).isEmpty }),
                      let img = state.pageImages(tab, engine: m.engine, page: page).first else { break }
                tab.go(to: page)
                let key = EditPageKey(document: tab.id, page: page)
                state.selectedImage = (key, img.index)
                if what == "crop" {
                    let keep = img.rect.cgRect.insetBy(dx: img.rect.cgRect.width * 0.1, dy: img.rect.cgRect.height * 0.1)
                    state.crop = CropSession(key: key, index: img.index, keep: keep, frame: img.frame.cgRect.union(img.rect.cgRect), initial: img.rect.cgRect, hasCrop: img.hasCrop)
                }
            case "added":
                m.quickTool = .select
                revealEditPanel(m)
                state.installKeyMonitor(m)
                let page = tab.currentPage
                let key = EditPageKey(document: tab.id, page: page)
                m.applyEdit(tab) { try m.engine.addText(document: tab.id, page: UInt32(page), rect: EditRect(x0: 80, y0: 90, x1: 280, y1: 104.4), text: "Added with Select", style: state.newTextStyle) }
                state.selectedAdded = (key, UInt32(max(state.addedItems(tab, engine: m.engine, page: page).count - 1, 0)))
            case "add-text":
                m.quickTool = .addText
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    state.draft = TextDraft(key: EditPageKey(document: tab.id, page: tab.currentPage), index: nil, rect: EditRect(x0: 80, y0: 90, x1: 280, y1: 104.4), text: "Hello Maestro", style: state.newTextStyle)
                }
            case "marks": m.run("edit.header_footer")
            case "watermark": m.run("edit.watermark")
            case "background": m.run("edit.background")
            case "link":
                openLinkProperties(m, key: EditPageKey(document: tab.id, page: tab.currentPage), rect: EditRect(x0: 50, y0: 50, x1: 150, y1: 70), existing: nil)
            case "paragraph", "outlines":
                m.quickTool = .editText
                state.installKeyMonitor(m)
                guard let page = (0..<tab.pageCount).first(where: { p in state.textBlocks(tab, engine: m.engine, page: p).contains { !$0.invisible && $0.text.count > 20 && $0.size < 30 } }) else { break }
                tab.go(to: page)
                // Again once a turned view has laid its pages out.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { tab.go(to: page) }
                let key = EditPageKey(document: tab.id, page: page)
                if what == "paragraph", let b = state.textBlocks(tab, engine: m.engine, page: page).first(where: { !$0.invisible && $0.text.count > 20 && $0.size < 30 }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { state.openParagraph(b, key: key, model: m) }
                }
            default: break
            }
        }
    }
    #endif

    /// The Edit panel shows in the tools pane.
    static func panelOpen(_ m: AppModel) -> Bool {
        m.leftOpen && m.leftPanel == .tool("edit")
    }

    /// Added text and images can be selected, moved and edited (upstream `editing_content`): the
    /// Edit panel is open, or Add text or Edit text & images is in use.
    static func editsContent(_ m: AppModel) -> Bool {
        panelOpen(m) || m.quickTool == .addText || m.quickTool == .editText
    }

    /// Paste: an image from the pasteboard onto `page`, fitted to 80 % of the page and centred
    /// (upstream `paste_image`).
    @discardableResult
    static func pasteImage(_ m: AppModel, tab: DocumentTab, page: Int) -> Bool {
        guard tab.summary.pages.indices.contains(page),
              let image = NSPasteboard.general.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage,
              let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return false }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pasted image \(UUID().uuidString).png")
        do { try png.write(to: url) } catch { m.errorMessage = error.localizedDescription; return true }
        defer { try? FileManager.default.removeItem(at: url) }
        let p = tab.summary.pages[page]
        let rect = pastedImageRect(page: CGSize(width: CGFloat(p.width), height: CGFloat(p.height)), pixels: CGSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        let count = EditContentState.shared.addedItems(tab, engine: m.engine, page: page).count
        m.applyEdit(tab) { try m.engine.addImage(document: tab.id, page: UInt32(page), path: url.path, rect: rect) }
        if m.errorMessage == nil {
            EditContentState.shared.clearSelection()
            EditContentState.shared.selectedAdded = (EditPageKey(document: tab.id, page: page), UInt32(count))
        }
        return true
    }

    /// A pasted picture's box: its pixels as points, shrunk to 80 % of the page, centred.
    static func pastedImageRect(page: CGSize, pixels: CGSize) -> EditRect {
        let w = Double(page.width), h = Double(page.height)
        let iw = Double(max(pixels.width, 1)), ih = Double(max(pixels.height, 1))
        let k = min(w * 0.8 / iw, h * 0.8 / ih, 1)
        return EditRect(x0: (w - iw * k) / 2, y0: (h - ih * k) / 2, x1: (w + iw * k) / 2, y1: (h + ih * k) / 2)
    }

    /// Image menu ▸ Add a sticky note here: the note composer at the picture's centre.
    static func addNote(_ m: AppModel, tab: DocumentTab, page: Int, at rect: EditRect) {
        let centre = ViewPoint(x: (rect.x0 + rect.x1) / 2, y: (rect.y0 + rect.y1) / 2)
        CommentsStore.shared.state(tab).composer = CommentComposer(page: page, at: centre, kind: .note, text: "")
    }

    /// Image menu ▸ Recognize Text…: the dialog set to the picture's page.
    static func recognizeText(_ m: AppModel, page: Int) {
        let cp = ConvertProtectState.shared
        cp.ocr.pages = .range
        cp.ocr.from = page + 1
        cp.ocr.to = page + 1
        m.run("ocr.recognize")
    }

    /// Image menu ▸ Redact Image: a mark over the picture with the Redaction Tool Properties.
    static func redactImage(_ m: AppModel, tab: DocumentTab, page: Int, index: UInt32) {
        var look = ConvertProtectState.shared.redactPrefs.look
        let author = CommentsStore.shared.author.trimmingCharacters(in: .whitespaces)
        if !author.isEmpty { look.author = author }
        m.applyEdit(tab) { try m.engine.redactPageImageWith(document: tab.id, page: UInt32(page), index: index, look: look) }
        if m.errorMessage == nil { m.toast(String(localized: "The image is marked for redaction. Apply it with Redact a PDF")) }
    }

    /// Show the Edit panel in the tools pane (upstream `reveal_tools` with `LeftPanel::Tool("edit")`).
    static func revealEditPanel(_ m: AppModel) {
        m.allToolsExpanded = false
        m.leftPanel = .tool("edit")
        m.leftOpen = true
    }

    /// Leave Edit text & images: open text is applied and selections drop.
    static func putDownEditText(_ m: AppModel) {
        let state = EditContentState.shared
        state.applyParagraph(m)
        state.finishDraft(m)
        state.clearSelection()
        m.quickTool = .select
    }

    static func addImageDialog(_ m: AppModel) {
        guard let tab = m.activeTab else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .bmp, UTType("public.jpeg-2000") ?? .image]
        panel.message = String(localized: "Add image")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let page = tab.currentPage
        let count = EditContentState.shared.addedItems(tab, engine: m.engine, page: page).count
        m.applyEdit(tab) { try m.engine.addImage(document: tab.id, page: UInt32(page), path: url.path, rect: nil) }
        EditContentState.shared.selectedAdded = (EditPageKey(document: tab.id, page: page), UInt32(count))
    }

    static func replaceAddedImage(_ m: AppModel, page: Int, index: UInt32) {
        guard let tab = m.activeTab, let url = pickImage(String(localized: "Replace image")) else { return }
        m.applyEdit(tab) { try m.engine.replaceAddedImage(document: tab.id, page: UInt32(page), index: index, path: url.path) }
    }

    static func replacePageImage(_ m: AppModel, page: Int, index: UInt32) {
        guard let tab = m.activeTab, let url = pickImage(String(localized: "Replace image")) else { return }
        m.applyEdit(tab) { try m.engine.editPageImage(document: tab.id, page: UInt32(page), index: index, change: .replace(path: url.path)) }
    }

    static func pickImage(_ message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .bmp, UTType("public.jpeg-2000") ?? .image]
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Save Image As…
    static func savePageImage(_ m: AppModel, page: Int, index: UInt32) {
        guard let tab = m.activeTab else { return }
        do {
            let file = try m.engine.pageImageForSaving(document: tab.id, page: UInt32(page), index: index)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "\(tab.title.replacingOccurrences(of: ".pdf", with: "")) image \(index + 1).\(file.extension)"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try file.bytes.write(to: url)
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }

    /// Copy Image: its pixels to the pasteboard.
    static func copyPageImage(_ m: AppModel, page: Int, index: UInt32) -> Bool {
        guard let tab = m.activeTab else { return false }
        do {
            let px = try m.engine.pageImagePixels(document: tab.id, page: UInt32(page), index: index)
            let w = Int(px.width), h = Int(px.height)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32), let data = rep.bitmapData,
                  px.rgba.count >= w * h * 4 else { return false }
            px.rgba.withUnsafeBytes { raw in
                if let base = raw.baseAddress { data.update(from: base.assumingMemoryBound(to: UInt8.self), count: w * h * 4) }
            }
            let image = NSImage(size: NSSize(width: w, height: h))
            image.addRepresentation(rep)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
            return true
        } catch {
            m.errorMessage = error.localizedDescription
            return false
        }
    }

    static func attachFileDialog(_ m: AppModel) {
        guard let tab = m.activeTab else { return }
        let panel = NSOpenPanel()
        panel.message = String(localized: "Attach a file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        m.applyEdit(tab) { try m.engine.attachDocumentFile(document: tab.id, path: url.path) }
        if m.errorMessage == nil {
            m.rightPanel = .attachments
            m.lastRightPanel = .attachments
        }
    }

    static func linksFromURLs(_ m: AppModel) {
        guard let tab = m.activeTab else { return }
        do {
            let result = try m.engine.createLinksFromUrls(document: tab.id)
            tab.update(result.summary)
            m.refreshCommands()
            switch result.count {
            case 0: m.toast(String(localized: "No unlinked web addresses were found in the text"))
            case 1: m.toast(String(localized: "Created 1 link"))
            default: m.toast(String(localized: "Created \(result.count) links"))
            }
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }

    static func removeAllLinks(_ m: AppModel) {
        guard let tab = m.activeTab else { return }
        do {
            let result = try m.engine.removeAllLinks(document: tab.id)
            tab.update(result.summary)
            m.refreshCommands()
            switch result.count {
            case 0: m.toast(String(localized: "No links to remove"))
            case 1: m.toast(String(localized: "Removed 1 link"))
            default: m.toast(String(localized: "Removed \(result.count) links"))
            }
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }

    static func openMarks(_ m: AppModel, kind: PageMarkKind, replace: Bool) {
        guard m.activeTab != nil else { return }
        let state = EditContentState.shared
        state.marks.kind = kind
        state.marks.replace = replace
        state.marks.preview = nil
        if kind == .background { state.marks.bg.replaceBackdrop = true }
        m.activeDialog = marksDialog
    }

    /// Open Link Properties for a new link area or an existing link (upstream `open_link_props`).
    static func openLinkProperties(_ m: AppModel, key: EditPageKey, rect: EditRect?, existing: EditLinkInfo?) {
        var d = LinkDraft(key: key, rect: rect ?? existing?.rect ?? EditRect(x0: 0, y0: 0, x1: 0, y1: 0), index: existing?.index)
        if let l = existing {
            d.appearance = l.appearance
            switch l.target {
            case .page(let p):
                d.web = false
                d.target = Int(p) + 1
            case .web(let url):
                d.web = true
                d.url = url
            case .other:
                d.preserveAction = true
            }
        }
        EditContentState.shared.linkDraft = d
        m.activeDialog = linkDialog
    }
}
