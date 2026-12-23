import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Renders page thumbnails on demand, off the main thread, apart from the canvas's queue.
@MainActor
@Observable
final class ThumbnailCache {
    private(set) var images: [Int: CGImage] = [:]
    @ObservationIgnored private var width: UInt32 = 0
    @ObservationIgnored private var revision = -1
    @ObservationIgnored private var pending: Set<Int> = []
    @ObservationIgnored private var queue: [Int] = []
    @ObservationIgnored private var running = false

    private static var caches: [UInt64: ThumbnailCache] = [:]
    static func cache(for tab: DocumentTab) -> ThumbnailCache {
        if let c = caches[tab.id] { return c }
        let c = ThumbnailCache()
        caches[tab.id] = c
        return c
    }

    /// Drop a closed document's thumbnails.
    static func forget(_ id: UInt64) { caches[id] = nil }

    func image(page: Int) -> CGImage? { images[page] }

    /// Ask for `page` at `width` device pixels (bucketed so small slider moves reuse images).
    func request(page: Int, width: CGFloat, tab: DocumentTab, engine: Engine) {
        let bucket = UInt32(max(64, (width / 48).rounded(.up) * 48))
        if bucket != self.width || tab.revision != revision {
            if tab.revision != revision { images.removeAll() }
            self.width = bucket
            revision = tab.revision
            pending.removeAll()
            queue.removeAll()
        }
        guard images[page] == nil || images[page].map({ UInt32($0.width) + 8 < bucket }) == true, !pending.contains(page) else { return }
        pending.insert(page)
        queue.append(page)
        pump(tab: tab, engine: engine)
    }

    private func pump(tab: DocumentTab, engine: Engine) {
        guard !running, !queue.isEmpty else { return }
        running = true
        let batch = Array(queue.prefix(4))
        queue.removeFirst(batch.count)
        let (id, width, rev) = (tab.id, self.width, revision)
        Task {
            let results = await Task.detached { (try? engine.renderThumbnails(document: id, pages: batch.map { UInt32($0) }, width: width)) ?? [] }.value
            if rev == self.revision {
                for r in results {
                    if r.error == nil, let image = PageRenderer.makeImage(r) { self.images[Int(r.page)] = image }
                    self.pending.remove(Int(r.page))
                }
            }
            batch.forEach { self.pending.remove($0) }
            self.running = false
            self.pump(tab: tab, engine: engine)
        }
    }
}

/// Header controls of the Pages panel: the selection count and Page tools.
struct PagesHeaderTools: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let editable: Bool

    static let tools: [(String, LocalizedStringKey)] = [
        ("page.insert_blank", "Insert a blank page after the selection"),
        ("page.insert", "Insert pages from a file after the selection…"),
        ("page.rotate_ccw", "Rotate the selected pages counterclockwise"),
        ("page.rotate", "Rotate the selected pages clockwise"),
        ("page.extract", "Extract the selected pages…"),
        ("page.delete", "Delete the selected pages"),
    ]

    var body: some View {
        if tab.selectedPages.count > 1 {
            Text("\(tab.selectedPages.count) pages selected")
                .font(Typography.secondaryMedium)
                .foregroundStyle(Palette.accent)
                .lineLimit(1)
                .fixedSize()
        }
        Menu {
            ForEach(Self.tools.indices, id: \.self) { i in
                let (id, label) = Self.tools[i]
                Button {
                    model.run(id)
                } label: {
                    Label(label, icon: Symbols.name(for: model.command(id)?.icon ?? ""))
                }
                .disabled(!model.isEnabled(id))
            }
        } label: {
            Image(icon: "ellipsis").font(.system(size: 12)).frame(width: 26, height: 26)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!editable)
        .help("Page tools")
        .accessibilityLabel("Page tools")
    }
}

/// Inspector ▸ Pages (upstream `panels/pages.rs`): the thumbnail size control and the
/// thumbnails, with multi-select, drag to reorder, files dropped between pages and a context
/// menu.
struct PagesPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @State private var dropGap: Int?
    @State private var dragging: [Int]?
    @FocusState private var focused: Bool

    private static let zoomRange: ClosedRange<Double> = 0.5...1.5

    var body: some View {
        let state = ReadingStore.state(for: tab)
        let editable = (try? model.engine.readingPermissions(document: tab.id))?.assemble ?? false
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Pages"), count: "\(tab.pageCount)") {
                PagesHeaderTools(tab: tab, editable: editable)
            }
            sizeControl(state)
                .padding(.horizontal, Metrics.panelPadding)
                .padding(.bottom, 6)
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView {
                        thumbnails(width: proxy.size.width, state: state, editable: editable)
                            .padding(.bottom, 12)
                    }
                    .onChange(of: tab.currentPage, initial: true) { _, page in
                        if dragging == nil { withAnimation(nil) { reader.scrollTo(page, anchor: nil) } }
                    }
                }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        // ⌘A selects every page while the panel has focus (ReadingKeys).
        .onChange(of: focused, initial: true) { _, has in ReadingStore.state(for: tab).pagesFocused = has }
        .onDisappear { ReadingStore.state(for: tab).pagesFocused = false }
        .onKeyPress(.escape) {
            guard !tab.selectedPages.isEmpty else { return .ignored }
            clearSelection(keeping: tab.currentPage)
            return .handled
        }
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
            guard editable else { return .ignored }
            deletePages()
            return .handled
        }
    }

    // MARK: Size

    private func sizeControl(_ state: ReadingState) -> some View {
        @Bindable var state = state
        // The size as an editable percentage beside the slider (F04).
        let percent = Binding<Double>(get: { state.thumbnailZoom * 100 }, set: { state.thumbnailZoom = $0 / 100 })
        return VStack(alignment: .leading, spacing: 2) {
            Text("Thumbnail size").font(Typography.secondary).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                IconButton(Symbols.name(for: "zoom-out"), help: "Smaller thumbnails", size: Metrics.headerButton, symbolSize: 13) {
                    state.thumbnailZoom = max(state.thumbnailZoom - 0.25, Self.zoomRange.lowerBound)
                }
                .disabled(state.thumbnailZoom <= Self.zoomRange.lowerBound)
                SliderField(
                    title: String(localized: "Thumbnail size"), value: percent,
                    range: (Self.zoomRange.lowerBound * 100)...(Self.zoomRange.upperBound * 100), step: 1, unit: "%")
                    .controlSize(.small)
                IconButton(Symbols.name(for: "zoom-in"), help: "Larger thumbnails", size: Metrics.headerButton, symbolSize: 13) {
                    state.thumbnailZoom = min(state.thumbnailZoom + 0.25, Self.zoomRange.upperBound)
                }
                .disabled(state.thumbnailZoom >= Self.zoomRange.upperBound)
            }
        }
    }

    // MARK: Thumbnails

    private func thumbnails(width available: CGFloat, state: ReadingState, editable: Bool) -> some View {
        let usual = min(max(available - 40, 1), 150)
        let w = min(usual * state.thumbnailZoom, max(available - 16, 1))
        let cache = ThumbnailCache.cache(for: tab)
        return LazyVStack(spacing: 4) {
            ForEach(0..<tab.pageCount, id: \.self) { index in
                let size = tab.summary.pages[index]
                let h = w * CGFloat(size.height) / CGFloat(max(size.width, 1))
                Thumbnail(
                    tab: tab, index: index, width: w, height: h, image: cache.image(page: index),
                    isCurrent: index == tab.currentPage, isPicked: tab.selectedPages.contains(index),
                    dropAbove: dropGap == index, dropBelow: dropGap == tab.pageCount && index == tab.pageCount - 1
                )
                .id(index)
                .onAppear { cache.request(page: index, width: w * 2, tab: tab, engine: model.engine) }
                .onChange(of: w) { _, new in cache.request(page: index, width: new * 2, tab: tab, engine: model.engine) }
                .onChange(of: tab.revision) { _, _ in cache.request(page: index, width: w * 2, tab: tab, engine: model.engine) }
                .onTapGesture { click(index) }
                // Assistive input (VoiceOver, Switch Control) activates it like a click.
                .accessibilityAction { click(index) }
                .contextMenu { contextMenu(index, editable: editable) }
                .onDrag {
                    beginDrag(index)
                    return NSItemProvider(object: "maestro-pages:\(tab.id)" as NSString)
                }
                .onDrop(of: [.plainText, .fileURL], delegate: PageDropDelegate(index: index, count: tab.pageCount, gap: $dropGap) { info, gap in
                    drop(info, at: gap, editable: editable)
                })
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }

    // MARK: Selection

    private func click(_ index: Int) {
        focused = true
        let flags = NSEvent.modifierFlags
        let state = ReadingStore.state(for: tab)
        state.pagesFocused = true
        if flags.contains(.command) {
            if tab.selectedPages.isEmpty { tab.selectedPages = [tab.currentPage] }
            if tab.selectedPages.contains(index) { tab.selectedPages.remove(index) } else { tab.selectedPages.insert(index) }
            state.selectAnchor = index
        } else if flags.contains(.shift) {
            let anchor = state.selectAnchor ?? tab.currentPage
            tab.selectedPages = Set(min(anchor, index)...max(anchor, index))
        } else {
            clearSelection(keeping: index)
            tab.go(to: index)
        }
    }

    private func clearSelection(keeping page: Int?) {
        tab.selectedPages = []
        ReadingStore.state(for: tab).selectAnchor = page
    }

    /// The selection, or the current page when none is.
    private var targetPages: [Int] {
        tab.selectedPages.isEmpty ? [tab.currentPage] : tab.selectedPages.sorted()
    }

    private func pick(_ index: Int) {
        if !targetPages.contains(index) {
            tab.selectedPages = [index]
            ReadingStore.state(for: tab).selectAnchor = index
        }
    }

    // MARK: Menu

    @ViewBuilder
    private func contextMenu(_ index: Int, editable: Bool) -> some View {
        Button("Extract pages") { pick(index); model.run("page.extract") }
        Button("Split document…") {
            pick(index)
            // The split dialog reads the selection, so the clicked page becomes it when none is.
            if tab.selectedPages.isEmpty { tab.selectedPages = [index] }
            model.run("page.split")
        }
        Button("Replace pages…") { pick(index); model.run("page.replace") }.disabled(!editable)
        Divider()
        Button("Cut") { pick(index); model.run("page.cut") }.disabled(!editable)
        Button("Copy") { pick(index); model.run("page.copy") }
        Button("Paste after") { pick(index); model.run("page.paste") }.disabled(!editable)
        Divider()
        Button("Delete pages") { pick(index); deletePages() }
            .disabled(!editable || targetPages.count >= tab.pageCount)
    }

    /// Delete the selection (or the current page), never every page. The current page stays on
    /// the page it showed, or the page after the deleted ones.
    private func deletePages() {
        let pages = targetPages
        guard !pages.isEmpty, pages.count < tab.pageCount else { return }
        let before = pages.filter { $0 < tab.currentPage }.count
        let current = min(max(tab.currentPage - before, 0), tab.pageCount - pages.count - 1)
        clearSelection(keeping: nil)
        model.applyEdit(tab) { try model.engine.thumbnailDeletePages(document: tab.id, pages: pages.map { UInt32($0) }) }
        tab.go(to: current, recordHistory: false)
    }

    // MARK: Drag and drop

    private func beginDrag(_ index: Int) {
        if !targetPages.contains(index) {
            tab.selectedPages = [index]
        }
        dragging = targetPages
    }

    private func drop(_ info: DropInfo, at gap: Int, editable: Bool) -> Bool {
        defer {
            dragging = nil
            dropGap = nil
        }
        guard editable else { return false }
        if let moving = dragging {
            let to = gap - moving.filter { $0 < gap }.count
            let contiguous = zip(moving, moving.dropFirst()).allSatisfy { $1 == $0 + 1 }
            if contiguous, to == moving.first { return true }
            let current = Self.movedIndex(tab.currentPage, moving: moving, to: to)
            model.applyEdit(tab) { try model.engine.thumbnailMovePages(document: tab.id, pages: moving.map { UInt32($0) }, to: UInt32(to)) }
            tab.selectedPages = Set(to..<(to + moving.count))
            tab.go(to: current, recordHistory: false)
            return true
        }
        // Files from outside go to the gap, in the order they were dropped, each after the one
        // before (upstream `insert_each`); the inserted pages are selected.
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        let tab = tab
        let model = model
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await Self.loadURL(provider) { urls.append(url) }
            }
            Self.insertFiles(urls, at: gap, model: model, tab: tab)
        }
        return true
    }

    private static func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
        }
    }

    /// Insert `urls` one after another from gap `at`, each an undo step, and select what came in.
    static func insertFiles(_ urls: [URL], at gap: Int, model: AppModel, tab: DocumentTab) {
        let start = min(max(gap, 0), tab.pageCount)
        var at = start
        for url in urls {
            let before = tab.pageCount
            model.applyEdit(tab) { try model.engine.thumbnailInsertFile(document: tab.id, path: url.path, at: UInt32(at)) }
            at += max(tab.pageCount - before, 0)
        }
        if at > start {
            tab.selectedPages = Set(start..<at)
            ReadingStore.state(for: tab).selectAnchor = start
        }
    }

    /// Where page `p` goes when `moving` (sorted) move to `to` (counted without them).
    static func movedIndex(_ p: Int, moving: [Int], to: Int) -> Int {
        if let k = moving.firstIndex(of: p) { return to + k }
        let rest = p - moving.filter { $0 < p }.count
        return rest >= to ? rest + moving.count : rest
    }
}

/// The gap a drag over thumbnail `index` points at: above its middle the gap before it, below
/// it the gap after it.
struct PageDropDelegate: DropDelegate {
    let index: Int
    let count: Int
    @Binding var gap: Int?
    let perform: (DropInfo, Int) -> Bool

    func dropUpdated(info: DropInfo) -> DropProposal? {
        gap = info.location.y < midY ? index : index + 1
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if gap == index || gap == index + 1 { gap = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        let g = info.location.y < midY ? index : index + 1
        return perform(info, min(g, count))
    }

    /// The middle of this thumbnail's own cell (pages of different shapes have cells of
    /// different heights).
    private var midY: CGFloat { (PageDropDelegate.cellHeights[index] ?? 200) / 2 }

    /// Each thumbnail's cell height, set as it lays out.
    @MainActor static var cellHeights: [Int: CGFloat] = [:]
}

struct Thumbnail: View {
    let tab: DocumentTab
    let index: Int
    let width: CGFloat
    let height: CGFloat
    let image: CGImage?
    let isCurrent: Bool
    let isPicked: Bool
    let dropAbove: Bool
    let dropBelow: Bool
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Rectangle().fill(.white)
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                }
            }
            .frame(width: width, height: height)
            .overlay {
                Rectangle().strokeBorder(isCurrent ? Palette.accent : Palette.separator, lineWidth: isCurrent ? 2 : 1).padding(isCurrent ? -2 : -1)
            }
            .padding(8)
            .background {
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                    .fill(isCurrent || isPicked ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear))
            }
            .overlay {
                if isPicked {
                    RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.5)
                }
            }
            Text(tab.pageLabel(index))
                .font(Typography.secondaryMedium)
                .foregroundStyle(isCurrent || isPicked ? Palette.accent : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .overlay(alignment: .top) { if dropAbove { dropLine.offset(y: -4) } }
        .overlay(alignment: .bottom) { if dropBelow { dropLine.offset(y: 4) } }
        .contentShape(Rectangle())
        .trackingHover($isHovered)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { PageDropDelegate.cellHeights[index] = $0 }
        .help(String(localized: "Page \(tab.pageLabel(index))"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Page \(tab.pageLabel(index))"))
        .accessibilityAddTraits(isPicked || isCurrent ? [.isButton, .isSelected] : .isButton)
    }

    private var dropLine: some View {
        Capsule().fill(Palette.accent).frame(width: width + 16, height: 3)
    }
}
