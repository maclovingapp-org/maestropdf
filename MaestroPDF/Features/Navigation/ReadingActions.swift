import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the reading interactions do: copy, select all, find, links, marquee zoom, snapshot.
@MainActor
enum ReadingActions {
    // MARK: Text selection

    /// Fill a selection's rectangles and text from the engine.
    static func resolve(_ selection: TextSelection, in model: AppModel, tab: DocumentTab) -> TextSelection? {
        var s = selection
        let run: TextRun?
        switch selection.span {
        case let .run(anchor, head):
            run = try? model.engine.textRun(document: tab.id, page: UInt32(selection.page), anchor: anchor, head: head)
        case let .column(rect):
            let r = NavViewRect(x0: Float(rect.minX), y0: Float(rect.minY), x1: Float(rect.maxX), y1: Float(rect.maxY))
            run = try? model.engine.textColumn(document: tab.id, page: UInt32(selection.page), rect: r)
        }
        guard let run else { return nil }
        s.rects = run.rects.map { CGRect(x: CGFloat($0.x0), y: CGFloat($0.y0), width: CGFloat($0.x1 - $0.x0), height: CGFloat($0.y1 - $0.y0)) }
        s.text = run.text
        s.quads = run.quads
        return s
    }

    /// Select all words on the current page, or the whole document while scrolling continuously.
    @discardableResult
    static func selectAll(_ model: AppModel) -> Bool {
        guard let tab = model.activeTab else { return false }
        let state = ReadingStore.state(for: tab)
        if tab.layout.isContinuous, tab.pageCount > 1 {
            state.selection = nil
            state.allText = true
            return true
        }
        state.allText = false
        guard let layout = layout(model, tab: tab, page: tab.currentPage), layout.glyphCount > 0 else { return false }
        state.selection = resolve(TextSelection(page: tab.currentPage, span: .run(anchor: 0, head: layout.glyphCount - 1)), in: model, tab: tab)
        return state.selection != nil
    }

    /// The selected text, if any.
    static func selectedText(_ model: AppModel, tab: DocumentTab) -> String? {
        let state = ReadingStore.state(for: tab)
        if state.allText { return (try? model.engine.documentText(document: tab.id)).flatMap { $0.isEmpty ? nil : $0 } }
        guard let s = state.selection, !s.text.isEmpty else { return nil }
        return s.text
    }

    /// Edit ▸ Copy: the selected text to the clipboard, when the document allows copying.
    @discardableResult
    static func copy(_ model: AppModel) -> Bool {
        guard let tab = model.activeTab, let text = selectedText(model, tab: tab) else { return false }
        guard (try? model.engine.canCopy(document: tab.id)) == true else {
            model.toast(String(localized: "The document's security settings don't allow copying text and images"))
            return true
        }
        AppModel.pasteboard.clearContents()
        AppModel.pasteboard.setString(text, forType: .string)
        // Copy with formatting: a run's fonts, sizes and styles go beside the plain text, for apps
        // that paste rich text. A capped copy would paste less than the plain text holds, so the
        // engine leaves it out then.
        if let html = richText(model, tab: tab), let data = html.data(using: .utf8) {
            AppModel.pasteboard.setData(data, forType: .html)
        }
        return true
    }

    /// The selection as an HTML fragment (a reading-order run on one page only).
    static func richText(_ model: AppModel, tab: DocumentTab) -> String? {
        let state = ReadingStore.state(for: tab)
        guard !state.allText, let s = state.selection, case let .run(anchor, head) = s.span else { return nil }
        return (try? model.engine.textRichCopy(document: tab.id, page: UInt32(s.page), anchor: anchor, head: head)) ?? nil
    }

    // MARK: Showing a place

    /// Go to `page` and scroll so view-space `y` of it (points from its top, before any view
    /// rotation) sits `margin` points below the top of the document area; `y` nil shows the
    /// page's top. `zoom` is the zoom the page will be shown at (when it is changing too).
    static func show(page: Int, y: CGFloat?, margin: CGFloat = 0, tab: DocumentTab, zoom: Double? = nil, recordHistory: Bool = true) {
        let target = min(max(page, 0), max(tab.pageCount - 1, 0))
        tab.go(to: target, recordHistory: recordHistory)
        let fraction = scrollFraction(page: target, y: y, margin: margin, tab: tab, zoom: zoom ?? tab.displayedZoom, viewport: ReadingStore.state(for: tab).viewport.height)
        let settle = zoom != nil
        // After the canvas has put the page at the top (and laid out a new zoom), place the point.
        Task { @MainActor in
            if settle { try? await Task.sleep(for: .milliseconds(60)) } else { await Task.yield() }
            tab.scrollRequest = DocumentTab.ScrollRequest(page: target, fraction: fraction)
        }
    }

    /// The anchor fraction for `DocumentTab.ScrollRequest` that puts view-space `y` of `page`
    /// `margin` points below the viewport's top. The canvas lines up the same fraction of the row
    /// and of the viewport (`offset = rowTop + f × (rowHeight − viewportHeight)`), so the
    /// fraction is the wanted offset into the row over that difference. The point is kept on its
    /// page, so the page stays the current one.
    static func scrollFraction(page: Int, y: CGFloat?, margin: CGFloat, tab: DocumentTab, zoom: Double, viewport: CGFloat) -> CGFloat {
        guard let y, viewport > 0 else { return 0 }
        let scale = CGFloat(zoom)
        let rowHeight = tab.pageSize(page).height * scale
        let mapped = PageMapper(tab: tab, page: page, scale: scale).toView(CGPoint(x: 0, y: y)).y
        let offset = min(max(mapped - margin, 0), max(rowHeight - 1, 0))
        let span = rowHeight - viewport
        guard abs(span) >= 1 else { return 0 }
        return offset / span
    }


    static func layout(_ model: AppModel, tab: DocumentTab, page: Int) -> PageTextLayout? {
        let state = ReadingStore.state(for: tab)
        state.sync(revision: tab.revision)
        if let l = state.layouts[page] { return l }
        guard let l = try? model.engine.pageTextLayout(document: tab.id, page: UInt32(page)) else { return nil }
        state.layouts[page] = l
        return l
    }

    static func links(_ model: AppModel, tab: DocumentTab, page: Int) -> [PageLink] {
        let state = ReadingStore.state(for: tab)
        state.sync(revision: tab.revision)
        if let l = state.links[page] { return l }
        let l = (try? model.engine.pageLinks(document: tab.id, page: UInt32(page))) ?? []
        state.links[page] = l
        return l
    }

    static func annotationRects(_ model: AppModel, tab: DocumentTab, page: Int) -> [CGRect] {
        let state = ReadingStore.state(for: tab)
        state.sync(revision: tab.revision)
        if let r = state.annotationRects[page] { return r }
        let rects = ((try? model.engine.pageAnnotationRects(document: tab.id, page: UInt32(page))) ?? []).map {
            CGRect(x: CGFloat($0.x0), y: CGFloat($0.y0), width: CGFloat($0.x1 - $0.x0), height: CGFloat($0.y1 - $0.y0))
        }
        state.annotationRects[page] = rects
        return rects
    }

    /// Add a highlight, underline or strikethrough over the selection (the floating action bar).
    static func markup(_ kind: String, model: AppModel, tab: DocumentTab) {
        let state = ReadingStore.state(for: tab)
        guard let s = state.selection, !s.quads.isEmpty else { return }
        state.clearSelection()
        // The Comments area's saved style for the tool and its author name (upstream
        // `prefs.style(tool)`, `prefs.author`).
        let store = CommentsStore.shared
        let tool: CommentTool = switch kind {
        case "underline": .underline
        case "strikeout": .strikeOut
        default: .highlight
        }
        model.applyEdit(tab) {
            try model.engine.selectionAddTextMarkup(document: tab.id, page: UInt32(s.page), kind: kind, quads: s.quads, style: store.style(tool), author: store.author)
        }
    }

    /// Add comment and Replace text on a selection (upstream `selection_actions`): the Comments
    /// area's composer opens at the selection's last line, a sticky note or the replacement for
    /// the selected text.
    static func compose(replace: Bool, model: AppModel, tab: DocumentTab) {
        let state = ReadingStore.state(for: tab)
        guard let s = state.selection, let first = s.rects.first, let last = s.rects.last else { return }
        state.clearSelection()
        let comments = CommentsStore.shared.state(tab)
        if replace {
            // The composer's replacement strikes out the text between these two points.
            let from = ViewPoint(x: Double(first.minX) + 0.5, y: Double(first.midY))
            let to = ViewPoint(x: Double(last.maxX) - 0.5, y: Double(last.midY))
            comments.composer = CommentComposer(page: s.page, at: from, kind: .replace(to: to), text: "")
        } else {
            comments.composer = CommentComposer(page: s.page, at: ViewPoint(x: Double(last.maxX), y: Double(last.minY)), kind: .note, text: "")
        }
    }

    // MARK: Find

    /// Edit ▸ Find (⌘F): open the find bar, or focus it.
    static func openFind(_ model: AppModel, inPanel: Bool) {
        guard let tab = model.activeTab else { return }
        let state = ReadingStore.state(for: tab)
        let find = state.find ?? FindState()
        find.inPanel = inPanel
        find.focusRequest += 1
        state.find = find
        if inPanel, model.rightPanel != .search { model.toggleRightPanel(.search) }
    }

    static func closeFind(_ tab: DocumentTab) {
        let state = ReadingStore.state(for: tab)
        state.find?.task?.cancel()
        state.find = nil
    }

    /// Search again after the query or the options changed: pages from the one the search starts
    /// from on, then the ones before, each page's matches as its text is read. While the reader
    /// leaves the view where the search put it, the first match at or after the starting page is
    /// selected and shown, even when an earlier page's matches arrive later; once they move the
    /// view (or pick a match), later pages only add to the list (upstream `Find` following).
    static func rerun(_ find: FindState, model: AppModel, tab: DocumentTab) {
        guard find.key != find.searchedKey else { return }
        find.searchedKey = find.key
        find.task?.cancel()
        find.matches = []
        find.current = nil
        find.searchedPages = 0
        let from = find.beginFollowing(viewed: tab.currentPage)
        let query = find.query
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let (engine, id, count) = (model.engine, tab.id, tab.pageCount)
        let (cs, ww) = (find.caseSensitive, find.wholeWords)
        let start = min(max(from, 0), max(count - 1, 0))
        let order = Array(start..<count) + Array(0..<start)
        find.task = Task { @MainActor [weak find] in
            for page in order {
                let hits = await Task.detached { (try? engine.findOnPage(document: id, page: UInt32(page), query: query, caseSensitive: cs, wholeWords: ww)) ?? [] }.value
                guard let find, !Task.isCancelled else { return }
                find.searchedPages += 1
                guard !hits.isEmpty else { continue }
                if let reveal = find.merge(hits, page: page, viewed: tab.currentPage) {
                    flash(reveal, tab: tab)
                }
            }
        }
    }

    /// Next or previous match, wrapping round the document.
    static func step(_ model: AppModel, forward: Bool) {
        guard let tab = model.activeTab, let find = ReadingStore.state(for: tab).find, !find.matches.isEmpty else { return }
        let n = find.matches.count
        let c = find.current ?? 0
        let next = forward ? (c + 1) % n : (c + n - 1) % n
        go(to: next, find: find, tab: tab)
    }

    /// Go to match `index` (next/previous, or a Search panel result): the reader's choice, so
    /// automatic following ends and the view history records it.
    static func go(to index: Int, find: FindState, tab: DocumentTab) {
        guard find.matches.indices.contains(index) else { return }
        find.current = index
        find.stopFollowing()
        let hit = find.matches[index]
        show(page: Int(hit.page), y: hit.rects.first.map { CGFloat($0.y0) }, margin: 60, tab: tab)
    }

    /// Show an automatically chosen match 60 points below the top, without a history entry.
    private static func flash(_ hit: FindHit, tab: DocumentTab) {
        show(page: Int(hit.page), y: hit.rects.first.map { CGFloat($0.y0) }, margin: 60, tab: tab, recordHistory: false)
    }

    // MARK: Links

    /// Follow a link (released over it with the Select tool).
    static func follow(_ link: PageLink, model: AppModel, tab: DocumentTab) {
        switch link.destination {
        case let .page(page, top):
            show(page: Int(page), y: top.map { CGFloat($0) }, tab: tab)
        case let .uri(url):
            requestURL(url, model: model)
        case .layers:
            model.applyEdit(tab) { try model.engine.followLayerLink(document: tab.id, link: link.id) }
        case let .remote(file, page, userTop, named):
            openRemote(RemoteLink(file: file, page: page, userTop: userTop, named: named), model: model, tab: tab)
        case let .other(name):
            model.toast(String(localized: "This PDF uses the unsupported \(name) action."))
        }
    }

    /// A document asks to open an address: web and email addresses wait for the user to allow them
    /// (the link prompt); anything else is refused with a notice.
    static func requestURL(_ raw: String, model: AppModel) {
        let checked = model.engine.checkDocumentUrl(raw: raw)
        guard checked.url != nil else {
            let reason = checked.refusal ?? ""
            model.toast(String(localized: "A link in this document tried to open an address Maestro PDF won't open: \(reason). Only web (http, https) and email (mailto) links open from documents."))
            return
        }
        LinkPrompt.pending = checked
        model.activeDialog = LinkPrompt.key
    }

    /// A link to another PDF and the place in it.
    struct RemoteLink {
        var file: String
        var page: UInt32?
        var userTop: Float?
        var named: String?
    }

    /// Follow a link to another PDF (upstream `open_remote_link`): the path is resolved against
    /// this document's folder and refused when it is a URL or not a local file; an absolute path
    /// waits for the reader to allow it. The linked PDF opens on the link's destination.
    private static func openRemote(_ link: RemoteLink, model: AppModel, tab: DocumentTab) {
        guard RemoteLinkPrompt.pending == nil, LinkPrompt.pending == nil else { return }
        let target: RemoteLinkTarget
        do {
            target = try model.engine.resolveRemoteLink(document: tab.id, file: link.file)
        } catch {
            model.toast(String(localized: "Couldn't follow linked PDF: \(error.localizedDescription)"))
            return
        }
        guard let path = target.path else {
            model.toast(String(localized: "Couldn't follow linked PDF: \(target.refusal ?? "")"))
            return
        }
        if target.absolute {
            RemoteLinkPrompt.pending = (tab.id, path, link)
            model.activeDialog = RemoteLinkPrompt.key
            return
        }
        openResolved(path: path, link: link, model: model)
    }

    /// Open the linked PDF and, once it is open, go to the link's destination.
    static func openResolved(path: String, link: RemoteLink, model: AppModel) {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "pdf" else {
            model.toast(String(localized: "Couldn't follow linked PDF: the linked file is not a .pdf file"))
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            model.toast(String(localized: "Couldn't follow linked PDF: \(url.lastPathComponent) was not found"))
            return
        }
        model.open(url: url)
        guard link.page != nil || link.named != nil else { return }
        Task { @MainActor in
            // Opening reads the file off the main thread; wait for its tab (at most ten seconds).
            for _ in 0..<100 {
                if let opened = model.tabs.first(where: { $0.url?.standardizedFileURL == url.standardizedFileURL }) {
                    applyRemoteDestination(link, tab: opened, model: model)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// upstream `apply_remote_destination`.
    static func applyRemoteDestination(_ link: RemoteLink, tab: DocumentTab, model: AppModel) {
        if link.named != nil {
            model.toast(String(localized: "The linked PDF opened, but its named destination was not applied."))
            return
        }
        guard let page = link.page else { return }
        guard Int(page) < tab.pageCount else {
            model.toast(String(localized: "The linked PDF opened, but its page destination was out of range."))
            return
        }
        let top = link.userTop.flatMap { (try? model.engine.destinationViewTop(document: tab.id, page: page, userY: $0)) ?? nil }
        show(page: Int(page), y: top.map { CGFloat($0) }, tab: tab, zoom: tab.displayedZoom)
    }

    // MARK: Copy Image

    /// The picture under the pointer on `page`, as its index among the page's images.
    static func image(at point: CGPoint, page: Int, model: AppModel, tab: DocumentTab) -> UInt32? {
        (try? model.engine.navigationImageAt(document: tab.id, page: UInt32(page), x: Float(point.x), y: Float(point.y))) ?? nil
    }

    /// Copy Image (the picture's own pixels) or Copy Image in Original Format (its file: a JPEG
    /// as stored, otherwise PNG), from the page menu (upstream `copy_page_image`,
    /// `copy_page_image_file`).
    static func copyImage(page: Int, index: UInt32, originalFormat: Bool, model: AppModel, tab: DocumentTab) {
        guard (try? model.engine.canCopy(document: tab.id)) == true else {
            model.toast(String(localized: "The document's security settings don't allow copying text and images"))
            return
        }
        do {
            if originalFormat {
                let file = try model.engine.navigationCopyImageFile(document: tab.id, page: UInt32(page), index: index)
                let url = try clipboardFile(named: file.name, bytes: Data(file.bytes))
                AppModel.pasteboard.clearContents()
                AppModel.pasteboard.writeObjects([url as NSURL])
                model.toast(String(localized: "The image has been copied as a \(file.extension.uppercased()) file"))
            } else {
                let pixels = try model.engine.navigationCopyImage(document: tab.id, page: UInt32(page), index: index)
                guard let image = straightImage(pixels) else { throw CocoaError(.coderInvalidValue) }
                AppModel.pasteboard.clearContents()
                AppModel.pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
                model.toast(String(localized: "The image has been copied (\(pixels.width) × \(pixels.height) pixels)"))
            }
        } catch {
            model.toast(String(localized: "Couldn't copy the image: \(error.localizedDescription)"))
        }
    }

    /// Straight RGBA8 pixels as an image.
    static func straightImage(_ p: NavImagePixels) -> CGImage? {
        guard p.width > 0, p.height > 0, p.rgba.count == Int(p.width) * Int(p.height) * 4,
              let provider = CGDataProvider(data: Data(p.rgba) as CFData) else { return nil }
        return CGImage(
            width: Int(p.width), height: Int(p.height), bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(p.width) * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Write the copied file to the app's own clipboard folder in Caches (never the shared
    /// temporary folder), replacing the previous copy, and return its URL.
    static func clipboardFile(named name: String, bytes: Data) throws -> URL {
        let caches = AppModel.isTesting ? AppModel.applicationSupport
            : try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Maestro PDF").appendingPathComponent("Clipboard")
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    // MARK: Marquee zoom and snapshot

    /// A finished marquee drag (`rect` in page view space; empty for a click).
    static func finishMarquee(page: Int, rect: CGRect, model: AppModel, tab: DocumentTab, displayScale: CGFloat) {
        switch model.quickTool {
        case .marqueeZoom:
            let current = tab.displayedZoom
            let state = ReadingStore.state(for: tab)
            tab.fit = .none
            if rect.width * CGFloat(current) < 6 || rect.height * CGFloat(current) < 6 {
                // A click zooms in one step around the point.
                tab.zoom = min(current * 1.5, 64)
            } else {
                let area = state.readingArea.width > 1 ? state.readingArea : state.viewport
                let w = max(area.width - 2 * Metrics.canvasMargin, 100)
                let h = max(area.height - 2 * Metrics.canvasMargin, 100)
                tab.zoom = Double(min(max(min(w / rect.width, h / rect.height), 0.08), 64))
            }
            // The marquee's (or the click's) middle goes to the middle of the window.
            show(page: page, y: rect.midY, margin: state.viewport.height / 2, tab: tab, zoom: tab.zoom)
        case .snapshot:
            guard rect.width >= 2, rect.height >= 2 else { return }
            guard (try? model.engine.canCopy(document: tab.id)) == true else {
                model.toast(String(localized: "The document's security settings don't allow copying text and images"))
                return
            }
            let scale = Float(tab.displayedZoom * displayScale)
            let r = NavViewRect(x0: Float(rect.minX), y0: Float(rect.minY), x1: Float(rect.maxX), y1: Float(rect.maxY))
            let (engine, id) = (model.engine, tab.id)
            Task {
                let result = await Task.detached { () -> Result<RenderedImage, Error> in
                    do { return .success(try engine.renderRegion(document: id, page: UInt32(page), rect: r, scale: scale)) } catch { return .failure(error) }
                }.value
                switch result {
                case let .success(image):
                    guard let cg = PageRenderer.makeImage(image) else { return }
                    let ns = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    AppModel.pasteboard.clearContents()
                    AppModel.pasteboard.writeObjects([ns])
                    model.toast(String(localized: "The selected area has been copied (\(image.width) × \(image.height) pixels)"))
                case let .failure(error):
                    model.toast(String(localized: "Couldn't take the snapshot: \(error.localizedDescription)"))
                }
            }
        default:
            break
        }
    }
}

/// "Open this web page?" before a document's link opens an address (upstream `link_prompt`).
enum LinkPrompt {
    static let key = "navigation.link_prompt"
    @MainActor static var pending: CheckedUrl?
}

struct LinkPromptSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let pending = LinkPrompt.pending
        let email = pending?.isEmail ?? false
        DialogScaffold(symbol: Symbols.name(for: "external-link"),
                       title: email ? String(localized: "Write this email?") : String(localized: "Open this web page?"),
                       subtitle: email ? String(localized: "A link in this document wants to open your email app with this address.")
                                       : String(localized: "A link in this document wants to open this address in your browser."),
                       width: 460) {
            VStack(alignment: .leading, spacing: 10) {
                if let host = pending?.host {
                    Text(host).font(Typography.bodyEmphasis)
                    if pending?.mixedScripts == true {
                        Text("This web address mixes letters from different alphabets, a common way to imitate another site's name.")
                            .font(Typography.body).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
                    } else if pending?.international == true {
                        Text("This web address uses letters from another alphabet, which can look like familiar ones.")
                            .font(Typography.body).fixedSize(horizontal: false, vertical: true)
                    }
                }
                ScrollView {
                    Text(pending?.url ?? "").font(.system(.subheadline, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 120)
                .background(Palette.content, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.separator))
                Text("Only continue if you trust this document. An address can carry information from the document, such as what you typed into its form.")
                    .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            // Cancel stays the default (Return), as before.
            Spacer(minLength: 0)
            Button(email ? "Open email app" : "Open link") {
                if let s = pending?.url, let url = URL(string: s) { NSWorkspace.shared.open(url) }
                finish()
            }
            Button("Cancel", role: .cancel) { finish() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.pillPrimary)
        }
    }

    private func finish() {
        LinkPrompt.pending = nil
        model.activeDialog = nil
        dismiss()
    }
}

extension ReadingActions {
    /// Clear the page-text selection (other areas call this after acting on it, for example
    /// redact.mark, as upstream clears the selection after marking).
    @MainActor
    static func clearSelection(_ tab: DocumentTab) {
        ReadingStore.state(for: tab).selection = nil
    }
}
