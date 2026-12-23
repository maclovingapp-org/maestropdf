import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Organize pages: the thumbnail grid that replaces the canvas (upstream `canvas/organize.rs`).
/// Click selects, ⌘-click toggles, ⇧-click extends; double-click opens the page. Drag to move
/// pages (Option copies them), "+" between pages inserts files there, and files dropped from the
/// Finder go to the gap under the pointer.
struct OrganizeWorkspace: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let tab = model.activeTab {
            OrganizeGrid(tab: tab)
        }
    }
}

/// Cell geometry (upstream `organize_grid`, `grid_page_rect`).
enum OrganizeLayout {
    /// The cell: the page image scales with the zoom; the padding and the page number don't.
    static func cell(zoom: Double) -> CGSize { CGSize(width: 146 * zoom + 44, height: 194 * zoom + 88) }

    static func columns(width: CGFloat, cell: CGSize) -> Int { max(1, Int(((width - 40) / cell.width).rounded(.down))) }

    /// Where a page of `page` size is drawn in a cell: as large as the picture area allows, centred,
    /// narrowed only when it would reach the selection checkbox in the corner.
    static func pageRect(cell: CGSize, page: CGSize) -> CGRect {
        let area = CGRect(x: 0, y: 16, width: cell.width, height: max(1, cell.height - 88))
        let side: (CGFloat) -> CGFloat = { $0.isFinite ? max($0, 1) : 1 }
        let (w, h) = (side(page.width), side(page.height))
        func fit(_ margin: CGFloat) -> CGRect {
            let s = min(max(area.width - 2 * margin, 1) / w, area.height / h)
            return CGRect(x: area.midX - w * s / 2, y: area.midY - h * s / 2, width: w * s, height: h * s)
        }
        let wide = fit(16)
        let checkbox = CGRect(x: 8, y: 8, width: 20, height: 20).insetBy(dx: -4, dy: -4)
        return wide.intersects(checkbox) ? fit(30) : wide
    }

    /// The gap (0 = before the first page, n = after the last) nearest `p`, from the cell frames.
    static func gap(at p: CGPoint, cells: [(Int, CGRect)]) -> Int? {
        guard let best = cells.min(by: { distance($0.1, p) < distance($1.1, p) }) else { return nil }
        return p.x < best.1.midX ? best.0 : best.0 + 1
    }

    private static func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return dx * dx + dy * dy
    }

    /// Where pages dropped into `gap` land: positions counted without the moving pages.
    static func moveTarget(gap: Int, pages: [Int]) -> Int { gap - pages.filter { $0 < gap }.count }

    /// Whether a move would leave the pages where they are.
    static func isNoOpMove(pages: [Int], to: Int) -> Bool {
        guard let first = pages.first else { return true }
        let contiguous = zip(pages, pages.dropFirst()).allSatisfy { $1 == $0 + 1 }
        return contiguous && to == first
    }
}

struct OrganizeGrid: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Bindable var tab: DocumentTab
    @State private var visible: Set<Int> = []
    /// How many on-screen views show each page: a relayout builds a page's new cell before the
    /// old one goes, so a plain set would lose it.
    @State private var shown: [Int: Int] = [:]
    @State private var dragPages: [Int]?
    @State private var dragPoint: CGPoint?
    @State private var dropHover: CGPoint?
    @State private var fileDropActive = false
    @State private var keyMonitor: Any?
    @State private var pinchBase: Double?
    @State private var width: CGFloat = 800
    @State private var scrollOffset: CGFloat = 0
    @State private var scroll = ScrollPosition()
    @State private var scrollGeometry: ScrollGeometry?
    @State private var autoscrollTask: Task<Void, Never>?
    /// Option is down: a drag copies. Kept live by a modifier-key monitor, so the badge changes
    /// as soon as Option is pressed or released, without moving the pointer.
    @State private var optionHeld = false
    @State private var flagsMonitor: Any?
    @State private var renderTask: Task<Void, Never>?
    /// The pointer over the grid (content coordinates), for zooming about the page under it.
    @State private var hoverPoint: CGPoint?
    @State private var probe = GridProbe()
    @State private var middlePan = MiddlePanMonitor()
    @State private var secondaryClick = SecondaryClickMonitor()
    private var store: OrganizeStore { OrganizeStore.shared }

    var body: some View {
        let editable = model.isEnabled("page.rotate")
        VStack(spacing: 0) {
            OrganizeToolbar(tab: tab, editable: editable)
            Divider()
            grid(editable: editable)
        }
        .background(Palette.pasteboard)
        .onAppear {
            installKeys()
            installPointer()
            // Every way into the grid opens it on the page being read (upstream `open_organize`).
            if !tab.selectedPages.isEmpty, !tab.selectedPages.contains(tab.currentPage) {
                tab.selectedPages.removeAll()
                store.anchors[tab.id] = tab.currentPage
            }
            if store.reveal == nil { store.reveal = tab.currentPage }
        }
        .onDisappear(perform: removeKeys)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Organize pages"))
    }

    // MARK: Grid

    private func grid(editable: Bool) -> some View {
        let cell = OrganizeLayout.cell(zoom: store.gridZoom)
        let cols = OrganizeLayout.columns(width: width, cell: cell)
        let rows = stride(from: 0, to: tab.pageCount, by: cols).map { Array($0..<min($0 + cols, tab.pageCount)) }
        let left = max(0, (width - CGFloat(cols) * cell.width) / 2)
        let cells = cellFrames(cell: cell, cols: cols, left: left)
        return ScrollViewReader { reader in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(row, id: \.self) { i in
                                OrganizeCell(tab: tab, page: i, cell: cell, editable: editable, displayScale: displayScale)
                                    .id(i)
                                    .onAppear { appeared(i, true) }
                                    .onDisappear { appeared(i, false) }
                            }
                        }
                        .padding(.leading, left)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 20)
                .padding(.bottom, 20)
                .gesture(dragGesture(editable: editable, cells: cells), including: editable ? .all : .subviews)
                .overlay(alignment: .topLeading) {
                    overlays(editable: editable, cell: cell, cells: cells)
                }
                .coordinateSpace(.named(OrganizeGrid.space))
                .onContinuousHover(coordinateSpace: .named(OrganizeGrid.space)) { phase in
                    switch phase {
                    case .active(let p): hoverPoint = p
                    case .ended: hoverPoint = nil
                    }
                }
            }
            .background(GridProbeView(probe: probe))
            .scrollIndicators(.automatic)
            .scrollPosition($scroll)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in scrollOffset = y }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, g in scrollGeometry = g }
            .onAppear { scrollToReveal(reader) }
            .onChange(of: store.reveal) { _, _ in scrollToReveal(reader) }
        }
        .onChange(of: visible) { _, pages in requestImages(pages) }
        .onChange(of: store.gridZoom) { old, new in
            keepAnchor(from: old, to: new)
            requestImages(visible)
        }
        .onChange(of: tab.revision) { _, _ in requestImages(visible) }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    if pinchBase == nil { pinchBase = store.gridZoom }
                    store.setZoom((pinchBase ?? 1) * value.magnification)
                }
                .onEnded { _ in pinchBase = nil }
        )
        .onDrop(of: [.fileURL], delegate: GridFileDrop(
            editable: editable, cells: cells, offset: scrollOffset, hover: $dropHover, active: $fileDropActive,
            perform: { urls, gap in Organize.insert(model, files: urls, at: gap ?? tab.pageCount) }))
        .overlay {
            if fileDropActive && editable {
                RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.accent, lineWidth: 2).padding(2).allowsHitTesting(false)
            }
        }
    }

    static let space = "organize-grid"

    /// The grid's shape at `zoom` (cells laid out by rule: 20 pt above and below, centred rows).
    private func layout(zoom: Double) -> GridZoomAnchor.Layout {
        let cell = OrganizeLayout.cell(zoom: zoom)
        let cols = OrganizeLayout.columns(width: width, cell: cell)
        let left = max(0, (width - CGFloat(cols) * cell.width) / 2)
        return GridZoomAnchor.Layout(count: tab.pageCount, cols: cols, cell: cell, top: 20, left: left, bottom: 20)
    }

    /// A zoom keeps the page under the pointer (or else the first in view) where it was on screen
    /// (upstream `organize_grid` `grid_anchor`).
    private func keepAnchor(from old: Double, to new: Double) {
        guard old != new, dragPages == nil, let g = scrollGeometry,
              let (page, above) = GridZoomAnchor.pick(pointer: hoverPoint, layout: layout(zoom: old), offset: scrollOffset) else { return }
        let y = GridZoomAnchor.offset(index: page, above: above, layout: layout(zoom: new), viewport: g.containerSize.height)
        // The pointer stays put while the page under it moves back beneath it.
        if let p = hoverPoint { hoverPoint = CGPoint(x: p.x, y: p.y + y - scrollOffset) }
        scrollOffset = y
        scroll.scrollTo(y: y)
    }

    /// Middle-button drag pans the grid; a right-click selects the page under it first.
    private func installPointer() {
        middlePan.install(probe: probe, active: { [model, tab] in model.leftPanel == .organize && model.activeTab === tab }) { down in
            guard let g = scrollGeometry else { return }
            let y = MiddlePan.offset(from: scrollOffset, pointerDown: down, invert: Preferences.shared.invertMiddleDrag,
                                     maxOffset: g.contentSize.height - g.containerSize.height)
            scrollOffset = y
            scroll.scrollTo(y: y)
        }
        secondaryClick.install(probe: probe) { p in
            guard model.leftPanel == .organize, model.activeTab === tab,
                  let page = layout(zoom: store.gridZoom).index(at: CGPoint(x: p.x, y: p.y + scrollOffset)),
                  !tab.selectedPages.contains(page) else { return }
            tab.selectedPages = [page]
            store.anchors[tab.id] = page
            tab.go(to: page, recordHistory: false)
        }
    }

    private func appeared(_ page: Int, _ on: Bool) {
        let n = max(0, (shown[page] ?? 0) + (on ? 1 : -1))
        shown[page] = n == 0 ? nil : n
        if n > 0 { visible.insert(page) } else { visible.remove(page) }
    }

    /// Every cell's frame in the grid's coordinate space (the grid is laid out by rule, so cells
    /// in rows not yet built are known too).
    private func cellFrames(cell: CGSize, cols: Int, left: CGFloat) -> [(Int, CGRect)] {
        (0..<tab.pageCount).map { i in
            let row = i / cols, col = i % cols
            return (i, CGRect(x: left + CGFloat(col) * cell.width, y: 20 + CGFloat(row) * cell.height, width: cell.width, height: cell.height))
        }
    }

    @ViewBuilder
    private func overlays(editable: Bool, cell: CGSize, cells: [(Int, CGRect)]) -> some View {
        ZStack(alignment: .topLeading) {
            // Between pages (and at both ends): insert files right there.
            if editable && dragPages == nil {
                ForEach(gapButtons(cells: cells, cell: cell, visible: visible), id: \.gap) { g in
                    GapButton(label: g.label, height: cell.height - 88) { Organize.insertFromFile(model, at: g.gap) }
                        .position(g.at)
                }
            }
            if let pages = dragPages, let p = dragPoint, let gap = OrganizeLayout.gap(at: p, cells: cells) {
                gapBar(gap: gap, cells: cells)
                DragBadge(count: pages.count, copying: optionHeld)
                    .position(x: p.x + 40, y: p.y + 22)
            }
            if fileDropActive, editable, let p = dropHover, let gap = OrganizeLayout.gap(at: p, cells: cells) {
                gapBar(gap: gap, cells: cells)
                PlusBadge().position(x: p.x + 16, y: p.y + 16)
            }
        }
        .allowsHitTesting(dragPages == nil)
    }

    private struct GapSpot { let gap: Int; let at: CGPoint; let label: String }

    private func gapButtons(cells: [(Int, CGRect)], cell: CGSize, visible: Set<Int>) -> [GapSpot] {
        let mid: (CGRect) -> CGFloat = { $0.minY + 16 + (cell.height - 88) / 2 }
        var spots = cells.filter { visible.contains($0.0) }.map { i, r in
            GapSpot(gap: i, at: CGPoint(x: r.minX, y: mid(r)), label: String(localized: "Insert a file before page \(tab.pageLabel(i))"))
        }
        if let last = cells.last, visible.contains(last.0) {
            spots.append(GapSpot(gap: last.0 + 1, at: CGPoint(x: last.1.maxX, y: mid(last.1)), label: String(localized: "Insert a file at the end")))
        }
        return spots
    }

    private func gapBar(gap: Int, cells: [(Int, CGRect)]) -> some View {
        let frame = cells.first { $0.0 == gap }?.1
        let x = frame.map { $0.minX + 3 } ?? (cells.last.map { $0.1.maxX - 3 } ?? 0)
        let row = frame ?? cells.last?.1 ?? .zero
        return Capsule().fill(Palette.accent)
            .frame(width: 3, height: max(0, row.height - 20))
            .position(x: x, y: row.midY)
            .allowsHitTesting(false)
    }

    private func dragGesture(editable: Bool, cells: [(Int, CGRect)]) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(OrganizeGrid.space))
            .onChanged { value in
                guard editable else { return }
                if dragPages == nil {
                    // The page the drag started on; a drag from between cells moves nothing.
                    guard let page = cells.first(where: { $0.1.contains(value.startLocation) })?.0 else { return }
                    if !tab.selectedPages.contains(page) {
                        tab.selectedPages = [page]
                        store.anchors[tab.id] = page
                    }
                    dragPages = tab.selectedPages.sorted()
                    optionHeld = NSEvent.modifierFlags.contains(.option)
                }
                dragPoint = value.location
                updateAutoscroll()
            }
            .onEnded { value in
                defer { dragPages = nil; dragPoint = nil; stopAutoscroll() }
                guard editable, let pages = dragPages, let gap = OrganizeLayout.gap(at: value.location, cells: cells) else { return }
                // Option held over the drop copies the pages into the gap instead of moving them.
                if NSEvent.modifierFlags.contains(.option) {
                    Organize.duplicate(model, pages: pages, at: gap)
                } else {
                    let to = OrganizeLayout.moveTarget(gap: gap, pages: pages)
                    if !OrganizeLayout.isNoOpMove(pages: pages, to: to) { Organize.move(model, pages: pages, to: to) }
                }
            }
    }

    // MARK: Autoscroll

    /// How close to the top or bottom edge a drag starts scrolling the grid.
    private static let autoscrollZone: CGFloat = 24

    /// Scroll speed (points per second) for a drag at `y` in a viewport `visible` (both in grid
    /// coordinates): faster the deeper into the edge zone, and faster still past the edge.
    static func autoscrollSpeed(y: CGFloat, visible: ClosedRange<CGFloat>) -> CGFloat {
        let zone = autoscrollZone
        guard visible.upperBound - visible.lowerBound > 3 * zone else { return 0 }
        let top = (visible.lowerBound + zone) - y, bottom = y - (visible.upperBound - zone)
        let depth = max(top, bottom)
        guard depth > 0 else { return 0 }
        let speed = 300 * min(depth / zone, 3)
        return top > bottom ? -speed : speed
    }

    private func currentAutoscrollSpeed() -> CGFloat {
        guard dragPages != nil, let p = dragPoint, let g = scrollGeometry else { return 0 }
        return Self.autoscrollSpeed(y: p.y, visible: g.visibleRect.minY...g.visibleRect.maxY)
    }

    /// Starts the scrolling loop while the drag sits in an edge zone; it stops itself when the
    /// pointer leaves the zone, the grid can't scroll further, or the drag ends.
    private func updateAutoscroll() {
        guard autoscrollTask == nil, currentAutoscrollSpeed() != 0 else { return }
        autoscrollTask = Task { @MainActor in
            var last = ContinuousClock.now
            // Where this loop last scrolled to: the scroll geometry can lag a frame behind.
            var offset: CGFloat?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                let now = ContinuousClock.now
                let dt = CGFloat((now - last) / .seconds(1))
                last = now
                let speed = currentAutoscrollSpeed()
                guard speed != 0, let g = scrollGeometry, let p = dragPoint else { break }
                let lowest = -g.contentInsets.top
                let highest = max(lowest, g.contentSize.height + g.contentInsets.bottom - g.containerSize.height)
                let from = offset ?? g.contentOffset.y
                let y = min(max(from + speed * min(dt, 0.05), lowest), highest)
                let delta = y - from
                guard abs(delta) > 0.01 else { break }
                offset = y
                scroll.scrollTo(y: y)
                // The content moves under a still pointer: keep the drop point under it.
                dragPoint = CGPoint(x: p.x, y: p.y + delta)
            }
            autoscrollTask = nil
        }
    }

    private func stopAutoscroll() {
        autoscrollTask?.cancel()
        autoscrollTask = nil
    }

    private func scrollToReveal(_ reader: ScrollViewProxy) {
        guard let page = store.reveal, page < tab.pageCount else { return }
        store.reveal = nil
        DispatchQueue.main.async { reader.scrollTo(page, anchor: .center) }
    }

    // MARK: Rendering

    /// Grid renders at the size drawn, bucketed so small zoom changes reuse rasters.
    private func requestImages(_ pages: Set<Int>) {
        // The engine keeps one queue per document and each request replaces it, so cells that
        // appear one by one are gathered into a single request.
        renderTask?.cancel()
        renderTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let ordered = visible.sorted()
            guard !ordered.isEmpty else { return }
            let cell = OrganizeLayout.cell(zoom: store.gridZoom)
            let scale = ordered.map { OrganizeCell.renderScale(tab: tab, page: $0, cell: cell, displayScale: displayScale) }.max() ?? 1
            tab.renderer.trim(around: ordered.first ?? tab.currentPage, limit: max(24, ordered.count * 2 + 8))
            tab.renderer.request(pages: ordered, scale: scale, preview: true, client: "organize")
            // A request dropped from the engine's queue stays "pending" in the shared renderer;
            // ask again for what is still missing, in the neighbouring scale bucket.
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            _ = tab.renderer.generation
            let missing = visible.sorted().filter { tab.renderer.anyImage(page: $0) == nil }
            if !missing.isEmpty { tab.renderer.request(pages: missing, scale: scale + 0.01, preview: true, client: "organize-fallback") }
        }
    }

    // MARK: Keys

    /// Delete/Backspace delete the selection (never every page), Esc clears it, ⌘C/⌘X/⌘V copy,
    /// cut and paste pages, ⌘+/−/0 size the grid; unless a text field or a sheet has the keys.
    private func installKeys() {
        if flagsMonitor == nil {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                let option = event.modifierFlags.contains(.option)
                MainActor.assumeIsolated { if optionHeld != option { optionHeld = option } }
                return event
            }
        }
        guard keyMonitor == nil else { return }
        let model = model
        let tab = tab
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated { OrganizeGrid.handle(event, model: model, tab: tab) }
            return handled ? nil : event
        }
    }

    private func removeKeys() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
        middlePan.remove()
        secondaryClick.remove()
        stopAutoscroll()
    }

    static func handle(_ event: NSEvent, model: AppModel, tab: DocumentTab) -> Bool {
        guard model.leftPanel == .organize, model.activeTab === tab, model.activeDialog == nil,
              let window = event.window, window.isKeyWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSText)
        else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        let editable = model.isEnabled("page.rotate")
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags == .command {
            switch key {
            case "c": Organize.copy(model, cut: false); return true
            case "x": if editable { Organize.copy(model, cut: true) }; return editable
            case "v": if editable { Organize.paste(model) }; return editable
            case "=", "+": OrganizeStore.shared.setZoom(OrganizeStore.shared.gridZoom * OrganizeStore.zoomStep); return true
            case "-": OrganizeStore.shared.setZoom(OrganizeStore.shared.gridZoom / OrganizeStore.zoomStep); return true
            case "0": OrganizeStore.shared.setZoom(1); return true
            default: return false
            }
        }
        guard flags.isEmpty else { return false }
        switch event.keyCode {
        case 51, 117: // Delete, Forward Delete
            guard editable else { return false }
            if Organize.targets(tab).count < tab.pageCount { Organize.delete(model) }
            return true
        case 53: // Escape
            Organize.clearSelection(tab)
            return true
        default:
            return false
        }
    }
}

// MARK: - Toolbar

/// The grid's toolbar: what is selected, move earlier/later, page size, Save pages and Close.
struct OrganizeToolbar: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    let editable: Bool
    private var store: OrganizeStore { OrganizeStore.shared }

    var body: some View {
        let targets = Organize.targets(tab)
        let (first, last) = (targets.first ?? 0, targets.last ?? 0)
        HStack(spacing: 4) {
            Text(label)
                .font(Typography.bodyMedium)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
            Group {
                IconButton("chevron.left", help: "Move earlier", size: 30, symbolSize: 13) {
                    Organize.move(model, pages: targets, to: first - 1)
                }
                .disabled(first == 0)
                IconButton("chevron.right", help: "Move later", size: 30, symbolSize: 13) {
                    Organize.move(model, pages: targets, to: first + 1)
                }
                .disabled(last + 1 >= tab.pageCount)
            }
            .disabled(!editable)
            .padding(.leading, 4)
            Spacer(minLength: 8)
            IconButton(Symbols.name(for: "zoom-out"), help: "Smaller pages", size: 30, symbolSize: 13) {
                store.setZoom(store.gridZoom / OrganizeStore.zoomStep)
            }
            .disabled(store.gridZoom <= OrganizeStore.zoomRange.lowerBound + 0.0001)
            Button { store.setZoom(1) } label: {
                Text("\(Int((store.gridZoom * 100).rounded()))%")
                    .font(Typography.secondaryMedium)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 44, height: 30)
                    .contentShape(Capsule())
            }
            .buttonStyle(IconButtonStyle(shape: AnyShape(Capsule())))
            .help("Reset page size")
            .accessibilityLabel("Reset page size")
            IconButton(Symbols.name(for: "zoom-in"), help: "Larger pages", size: 30, symbolSize: 13) {
                store.setZoom(store.gridZoom * OrganizeStore.zoomStep)
            }
            .disabled(store.gridZoom >= OrganizeStore.zoomRange.upperBound - 0.0001)
            PillButton(title: String(localized: "Save pages"), isPrimary: true) { model.save(tab) }
                .disabled(!tab.isDirty)
                .help(tab.isDirty ? "Save these pages as one PDF" : "No changes to save")
                .padding(.leading, 8)
            Button { Organize.close(model) } label: {
                Label("Close", icon: "xmark").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .help("Back to the document")
            .padding(.leading, 4)
        }
        .controlSize(.regular)
        .padding(.leading, Metrics.hotbarClearance + 12)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background(Palette.window)
    }

    private var label: String {
        switch tab.selectedPages.count {
        case 0: String(localized: "Page \(tab.currentPage + 1) of \(tab.pageCount)")
        case 1: String(localized: "1 page selected")
        case let k: String(localized: "\(k) pages selected")
        }
    }
}

// MARK: - Cell

struct OrganizeCell: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    let page: Int
    let cell: CGSize
    let editable: Bool
    let displayScale: CGFloat
    @State private var hovered = false

    static func renderScale(tab: DocumentTab, page: Int, cell: CGSize, displayScale: CGFloat) -> Float {
        let size = pageSize(tab, page)
        let rect = OrganizeLayout.pageRect(cell: cell, page: size)
        let raw = Double(rect.width * displayScale / max(size.width, 1))
        return Float(min(max((raw * 8).rounded(.up) / 8, 0.125), 8))
    }

    /// The page's displayed size (after its own rotation; the view rotation doesn't apply here).
    static func pageSize(_ tab: DocumentTab, _ page: Int) -> CGSize {
        guard tab.summary.pages.indices.contains(page) else { return CGSize(width: 612, height: 792) }
        let p = tab.summary.pages[page]
        return CGSize(width: CGFloat(p.width), height: CGFloat(p.height))
    }

    var body: some View {
        let size = Self.pageSize(tab, page)
        let rect = OrganizeLayout.pageRect(cell: cell, page: size)
        let picked = tab.selectedPages.contains(page)
        let selected = picked || (tab.selectedPages.isEmpty && page == tab.currentPage)
        let label = tab.pageLabel(page)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Palette.selectionFill : (hovered ? Palette.hover.opacity(0.7) : .clear))
                .overlay {
                    if picked { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.5) }
                }
                .padding(6)
            pageImage(rect: rect)
            Toggle(isOn: Binding(get: { picked }, set: { _ in
                Organize.click(tab, page: page, shift: false, command: true)
                tab.go(to: page, recordHistory: false)
            })) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 20, height: 20)
                .position(x: 18, y: 18)
                .help("Select page \(label)")
                .accessibilityLabel("Select page \(label)")
            Text(label)
                .font(Typography.secondaryMedium)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: max(0, cell.width - 12))
                .position(x: cell.width / 2, y: cell.height - 48)
                .help(label)
            if selected || hovered {
                actions(label: label)
                    .position(x: cell.width / 2, y: cell.height - 24)
            }
        }
        .frame(width: cell.width, height: cell.height)
        .contentShape(Rectangle())
        .trackingHover($hovered)
        .onTapGesture(count: 2) {
            Organize.close(model)
            tab.go(to: page)
        }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            Organize.click(tab, page: page, shift: flags.contains(.shift), command: flags.contains(.command))
            tab.go(to: page, recordHistory: false)
        }
        .contextMenu { contextMenu }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Page \(label)"))
        .accessibilityAddTraits(picked ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction {
            Organize.click(tab, page: page, shift: false, command: false)
            tab.go(to: page, recordHistory: false)
        }
        .accessibilityAction(named: "Open page") {
            Organize.close(model)
            tab.go(to: page)
        }
    }

    private func pageImage(rect: CGRect) -> some View {
        let scale = Self.renderScale(tab: tab, page: page, cell: cell, displayScale: displayScale)
        _ = tab.renderer.generation
        let image = tab.renderer.image(page: page, scale: scale) ?? tab.renderer.anyImage(page: page)
        return ZStack {
            Rectangle().fill(.white)
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .overlay(Rectangle().strokeBorder(Palette.separator, lineWidth: 1).padding(-1))
        .shadow(color: Palette.pageShadow, radius: 1.5, y: 1)
        .offset(x: rect.minX, y: rect.minY)
        .accessibilityHidden(true)
    }

    /// Local actions always target this page; the panel and toolbar act on the selection.
    private func actions(label: String) -> some View {
        HStack(spacing: 3) {
            IconButton(Symbols.name(for: "rotate-ccw"), help: "Rotate page \(label) counterclockwise", size: Metrics.headerButton, symbolSize: 12) {
                Organize.rotate(model, pages: [page], degrees: -90)
            }
            IconButton(Symbols.name(for: "rotate-cw"), help: "Rotate page \(label) clockwise", size: Metrics.headerButton, symbolSize: 12) {
                Organize.rotate(model, pages: [page], degrees: 90)
            }
            IconButton(Symbols.name(for: "trash-2"), help: "Delete page \(label)", size: Metrics.headerButton, symbolSize: 12) {
                Organize.delete(model, pages: [page])
            }
            .disabled(tab.pageCount <= 1)
        }
        .disabled(!editable)
        .frame(width: 84, height: 26)
    }

    /// Right-click: Extract, Split, Replace, Cut, Copy, Paste (on the selection, or this page).
    @ViewBuilder private var contextMenu: some View {
        Button("Extract pages") { pick(); Organize.openExtract(model) }
        Button("Split document…") { pick(); Organize.openSplit(model, beforeSelected: true) }
        Button("Replace pages…") { pick(); Organize.replaceFromFile(model) }.disabled(!editable)
        Divider()
        Button("Cut") { pick(); Organize.copy(model, cut: true) }.disabled(!editable)
        Button("Copy") { pick(); Organize.copy(model, cut: false) }
        Button("Paste after") { pick(); Organize.paste(model) }.disabled(!editable)
    }

    /// The menu acts on the selection when it holds this page, else on this page alone.
    private func pick() {
        if !tab.selectedPages.contains(page) {
            tab.selectedPages = [page]
            tab.go(to: page, recordHistory: false)
        }
    }
}

// MARK: - Small pieces

/// A "+" on a gap of the grid: insert files there.
private struct GapButton: View {
    let label: String
    let height: CGFloat
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if hovered {
                    Capsule().fill(Palette.accent).frame(width: 3, height: height)
                }
                Circle()
                    .fill(hovered ? Palette.accent : Palette.window)
                    .overlay(Circle().strokeBorder(hovered ? Palette.accent : Palette.separator))
                    .frame(width: 18, height: 18)
                Image(icon: "plus").font(.system(size: 9, weight: .bold)).foregroundStyle(hovered ? AnyShapeStyle(Palette.onAccent) : AnyShapeStyle(.secondary))
            }
            .frame(width: 22, height: hovered ? height : 22)
            .contentShape(Circle().inset(by: -2))
        }
        .buttonStyle(.plain)
        .trackingHover($hovered)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// "{n} pages" by the pointer while dragging, with a "+" when the drop copies.
private struct DragBadge: View {
    let count: Int
    let copying: Bool
    var body: some View {
        HStack(spacing: 6) {
            if copying { PlusBadge() }
            Text(count == 1 ? String(localized: "1 page") : String(localized: "\(count) pages"))
                .font(Typography.secondaryMedium)
                .foregroundStyle(Palette.accent)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .floating(in: Capsule())
        .allowsHitTesting(false)
    }
}

private struct PlusBadge: View {
    var body: some View {
        Image(icon: "plus")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Palette.onAccent)
            .frame(width: 18, height: 18)
            .background(Palette.accent, in: Circle())
            .allowsHitTesting(false)
    }
}

/// Files dragged in from the Finder go to the gap under the pointer.
private struct GridFileDrop: DropDelegate {
    let editable: Bool
    let cells: [(Int, CGRect)]
    /// How far the grid is scrolled: drop locations are in the viewport, cells in the content.
    let offset: CGFloat
    @Binding var hover: CGPoint?
    @Binding var active: Bool
    let perform: ([URL], Int?) -> Void

    func validateDrop(info: DropInfo) -> Bool { editable && info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { active = true; hover = gridPoint(info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        hover = gridPoint(info)
        return DropProposal(operation: editable ? .copy : .forbidden)
    }
    func dropExited(info: DropInfo) { active = false; hover = nil }

    func performDrop(info: DropInfo) -> Bool {
        let gap = OrganizeLayout.gap(at: gridPoint(info), cells: cells)
        active = false
        hover = nil
        let providers = info.itemProviders(for: [.fileURL])
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await Self.load(provider) { urls.append(url) }
            }
            if !urls.isEmpty { perform(urls, gap) }
        }
        return true
    }

    private func gridPoint(_ info: DropInfo) -> CGPoint { CGPoint(x: info.location.x, y: info.location.y + offset) }

    private static func load(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}
