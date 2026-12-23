import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The grid view (`combine_grid.rs`, `combine_grid/card.rs`): a thumbnail of the first page each
/// file adds (a stack when it adds more), or an expanded file's pages; cards are selected, moved
/// by dragging, removed, expanded and shown large.
struct CombineGrid: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var width: CGFloat = 600
    @State private var scroll = ScrollPosition()
    @State private var scrollOffset: CGFloat = 0
    @State private var viewport: CGFloat = 0
    /// The pointer over the cards (content coordinates), for zooming about the card under it.
    @State private var hoverPoint: CGPoint?
    /// The card a zoom gesture keeps in place, so a slider drag or a pinch doesn't drift.
    @State private var zoomAnchor: (key: String, above: CGFloat, at: Date)?
    /// A card being dragged over the grid: the pointer's height in the view, and when it last
    /// left a card (it is over none once that is a moment ago).
    @State private var edgeDrag: (y: CGFloat, exitedAt: Date?)?
    @State private var edgeTask: Task<Void, Never>?

    /// The box a page is fitted in at 100%, and the room the card adds around it.
    static let paper = CGSize(width: 132, height: 172)
    static let around = CGSize(width: 52, height: 90)

    var body: some View {
        let store = model.home.combine
        let fit = CGSize(width: Self.paper.width * store.zoom, height: Self.paper.height * store.zoom)
        let cell = CGSize(width: fit.width + Self.around.width, height: fit.height + Self.around.height)
        let columns = max(1, Int((width - 16) / cell.width))
        let cells = store.state?.cells ?? []
        let layout = layout(zoom: store.zoom)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell.width), spacing: 0), count: columns), spacing: 0) {
                    ForEach(Array(cells.enumerated()), id: \.offset) { index, c in
                        if let row = store.rows[homeSafe: Int(c.fileIndex)] {
                            CombineCard(row: row, cell: c, index: index, fit: fit, size: cell,
                                        band: Self.band(cells: cells, index: index, columns: columns)) { local, phase in
                                dragOver(card: index, at: local, phase: phase, layout: layout)
                            }
                            .id(cellID(c))
                        }
                    }
                }
                .padding(.top, Self.top)
                .padding(.bottom, Self.top)
                .frame(maxWidth: .infinity)
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hoverPoint = p
                    case .ended: hoverPoint = nil
                    }
                }
            }
            .scrollPosition($scroll)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in scrollOffset = y }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, h in viewport = h }
            .onChange(of: store.zoom) { old, new in keepAnchor(from: old, to: new) }
            .onChange(of: store.state?.cursor) { _, id in
                if let id { withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { proxy.scrollTo("file-\(id)") } }
            }
            .onDisappear { edgeTask?.cancel(); edgeTask = nil; edgeDrag = nil }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down) { press in keyPress(press, columns: columns) }
            // Pinch zooms the cards.
            .gesture(MagnifyGesture().onChanged { value in
                store.zoom = min(max(store.zoom * (1 + (value.magnification - 1) * 0.08), CombineStore.zoomRange.lowerBound), CombineStore.zoomRange.upperBound)
            })
            .simultaneousGesture(TapGesture().onEnded { focused = true })
        }
    }

    private func cellID(_ c: GridCell) -> String {
        if let p = c.page { return "page-\(c.fileId)-\(p.nth)" }
        return "file-\(c.fileId)"
    }

    /// Room above the first row and below the last (`combine_grid.rs` `TOP`).
    static let top: CGFloat = 12

    static func columns(width: CGFloat, cell: CGSize) -> Int { max(1, Int((width - 16) / cell.width)) }

    /// The grid's shape at `zoom`: equal cells in centred rows.
    private func layout(zoom: Double) -> GridZoomAnchor.Layout {
        let cell = CGSize(width: Self.paper.width * zoom + Self.around.width, height: Self.paper.height * zoom + Self.around.height)
        let cols = Self.columns(width: width, cell: cell)
        let count = model.home.combine.state?.cells.count ?? 0
        return GridZoomAnchor.Layout(count: count, cols: cols, cell: cell, top: Self.top,
                                     left: max(0, (width - CGFloat(cols) * cell.width) / 2), bottom: Self.top)
    }

    /// Which sides of a card join the band an expanded file's pages share on its row.
    nonisolated static func band(cells: [GridCell], index: Int, columns: Int) -> CombineBand? {
        guard let c = cells[homeSafe: index], c.page != nil else { return nil }
        let same: (Int) -> Bool = { i in cells[homeSafe: i].map { $0.page != nil && $0.fileId == c.fileId } ?? false }
        let col = index % max(columns, 1)
        return CombineBand(leading: col > 0 && same(index - 1), trailing: col + 1 < columns && same(index + 1))
    }

    /// A zoom keeps the card under the pointer (or else the first in view) as far below the top
    /// as it was; one card all through a gesture (`combine_grid.rs` `zoom_anchor`). Not while a
    /// card is dragged: the grid under it would change.
    private func keepAnchor(from old: Double, to new: Double) {
        let dragging = edgeDrag != nil && edgeDrag?.exitedAt == nil && NSEvent.pressedMouseButtons & 1 != 0
        guard old != new, !dragging, viewport > 0 else { return }
        let cells = model.home.combine.state?.cells ?? []
        let before = layout(zoom: old)
        var anchor: (index: Int, above: CGFloat)?
        if let a = zoomAnchor, Date().timeIntervalSince(a.at) < 0.5, let i = cells.firstIndex(where: { cellID($0) == a.key }) {
            anchor = (i, a.above)
        } else {
            anchor = GridZoomAnchor.pick(pointer: hoverPoint, layout: before, offset: scrollOffset)
        }
        guard let (index, above) = anchor, let c = cells[homeSafe: index] else { return }
        zoomAnchor = (cellID(c), above, Date())
        let y = GridZoomAnchor.offset(index: index, above: above, layout: layout(zoom: new), viewport: viewport)
        if let p = hoverPoint { hoverPoint = CGPoint(x: p.x, y: p.y + y - scrollOffset) }
        scrollOffset = y
        scroll.scrollTo(y: y)
    }

    // MARK: Dragging near the edges

    /// How close to the top or bottom a dragged card scrolls the grid, and by how much a frame.
    nonisolated static let edgeZone: CGFloat = 40
    nonisolated static let edgeStep: CGFloat = 12

    /// The scroll a dragged card at `y` (in the view) asks for each frame: up near the top,
    /// down near the bottom (`combine_grid.rs`).
    nonisolated static func edgeDelta(y: CGFloat, viewport: CGFloat) -> CGFloat {
        guard viewport > 2 * edgeZone, y >= 0, y <= viewport else { return 0 }
        if y < edgeZone { return -edgeStep }
        if y > viewport - edgeZone { return edgeStep }
        return 0
    }

    private func dragOver(card index: Int, at local: CGPoint, phase: CardDragPhase, layout: GridZoomAnchor.Layout) {
        switch phase {
        case .over:
            let y = layout.cellTop(index) + local.y - scrollOffset
            edgeDrag = (y, nil)
            startEdgeScroll()
        case .left:
            if let d = edgeDrag { edgeDrag = (d.y, Date()) }
        case .ended:
            edgeDrag = nil
        }
    }

    private func startEdgeScroll() {
        guard edgeTask == nil, let d = edgeDrag, Self.edgeDelta(y: d.y, viewport: viewport) != 0 else { return }
        edgeTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                // Over no card for a moment, or the mouse button is up: the drag left or ended.
                guard let d = edgeDrag, NSEvent.pressedMouseButtons & 1 != 0,
                      d.exitedAt.map({ Date().timeIntervalSince($0) < 0.25 }) ?? true else { break }
                let delta = Self.edgeDelta(y: d.y, viewport: viewport)
                let highest = max(0, layout(zoom: model.home.combine.zoom).contentHeight - viewport)
                let y = min(max(scrollOffset + delta, 0), highest)
                guard delta != 0, abs(y - scrollOffset) > 0.01 else { break }
                scrollOffset = y
                scroll.scrollTo(y: y)
            }
            edgeTask = nil
            if edgeDrag?.exitedAt != nil || NSEvent.pressedMouseButtons & 1 == 0 { edgeDrag = nil }
        }
    }

    /// Arrows step a file (Up/Down a row), Shift extends; ⌥↑/↓ move; Delete removes; Space shows
    /// it large; ⌘A selects all; ⌘+ / ⌘− / ⌘0 size the cards.
    private func keyPress(_ press: KeyPress, columns: Int) -> KeyPress.Result {
        let store = model.home.combine
        let shift = press.modifiers.contains(.shift)
        if press.modifiers.contains(.command) {
            switch press.characters {
            case "a": store.selectAll()
            case "+", "=": store.zoom = CombineStore.zoomStep(store.zoom, larger: true)
            case "-": store.zoom = CombineStore.zoomStep(store.zoom, larger: false)
            case "0": store.zoom = 1
            default: return .ignored
            }
            return .handled
        }
        let any = (store.state?.selectedCount ?? 0) > 0 || (store.state?.selectedPagesCount ?? 0) > 0
        switch press.key {
        case .upArrow where press.modifiers.contains(.option) && any: store.moveSelection(up: true)
        case .downArrow where press.modifiers.contains(.option) && any: store.moveSelection(up: false)
        case .upArrow: store.step(down: false, by: columns, extend: shift)
        case .downArrow: store.step(down: true, by: columns, extend: shift)
        case .leftArrow: store.step(down: false, by: 1, extend: shift)
        case .rightArrow: store.step(down: true, by: 1, extend: shift)
        case .delete, .deleteForward: if any { store.removeSelected() } else { return .ignored }
        case .space: if any { store.previewSelected() } else { return .ignored }
        default: return .ignored
        }
        return .handled
    }
}

extension Array {
    subscript(homeSafe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// One card: the paper with its thumbnail (or why there is none), the name, and, on hover, the
/// card's own actions.
private struct CombineCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let row: CombineRow
    let cell: GridCell
    let index: Int
    let fit: CGSize
    let size: CGSize
    var band: CombineBand?
    var dragOver: (CGPoint, CardDragPhase) -> Void = { _, _ in }
    @State private var isHovered = false
    @State private var dropEdge: HorizontalEdge?

    private var page: Int? {
        if let p = cell.page { return Int(p.page) }
        return row.firstPage.map(Int.init)
    }

    private var takes: Int { Int(row.taken ?? row.pages) }

    var body: some View {
        let store = model.home.combine
        let selected = cell.selected
        VStack(spacing: 0) {
            paper
                .frame(width: fit.width, height: fit.height, alignment: .bottom)
                .padding(.top, 32)
            labels.padding(.top, 8)
            Spacer(minLength: 0)
        }
        .frame(width: size.width - 8, height: size.height - 8)
        .background {
            if selected || isHovered {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Palette.selectionFill : Palette.hover.opacity(0.6))
                    .padding(2)
            }
        }
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.accent, lineWidth: 1.5).padding(2)
            }
        }
        .overlay(alignment: .top) {
            if isHovered { hoverBar.padding(.top, 32 - 26 + 2) }
        }
        .overlay(alignment: dropEdge == .leading ? .leading : .trailing) {
            if dropEdge != nil {
                Capsule().fill(Palette.accent).frame(width: 3).padding(.vertical, 12)
            }
        }
        .frame(width: size.width, height: size.height)
        .background {
            // An expanded file's pages on a row share one tinted band, so they read as one file.
            if let band {
                UnevenRoundedRectangle(
                    topLeadingRadius: band.leading ? 0 : 10, bottomLeadingRadius: band.leading ? 0 : 10,
                    bottomTrailingRadius: band.trailing ? 0 : 10, topTrailingRadius: band.trailing ? 0 : 10, style: .continuous)
                    .fill(Palette.accent.opacity(0.07))
                    .padding(.leading, band.leading ? 0 : 2)
                    .padding(.trailing, band.trailing ? 0 : 2)
                    .padding(.vertical, 4)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let mods = NSEvent.modifierFlags
            if let p = cell.page {
                store.clickPage(id: row.id, nth: p.nth, modifiers: mods)
            } else {
                store.click(index: Int(cell.fileIndex), modifiers: mods)
            }
        }
        .trackingHover($isHovered)
        .draggable(dragPayload)
        .onDrop(of: [.plainText], delegate: CardDropDelegate(width: size.width, edge: $dropEdge, over: dragOver) { text, after in
            _ = drop([text], after: after)
        })
        .contextMenu { menu }
        .unlockPrompt(store, at: .card(row.id))
        .help(tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(pagesText)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { store.click(index: Int(cell.fileIndex), modifiers: []) }
    }

    private var dragPayload: String {
        let revision = model.home.combine.state?.revision ?? 0
        if let p = cell.page { return CombineDrag.page(row.id, nth: p.nth, revision: revision) }
        return CombineDrag.file(row.id, revision: revision)
    }

    /// Before this card, or after it (the next place).
    private func drop(_ items: [String], after: Bool) -> Bool {
        let store = model.home.combine
        guard let s = store.state, let item = items.first else { return false }
        let next = s.cells[homeSafe: index + 1]
        if let (id, nth, revision) = CombineDrag.parsePage(item) {
            let gap = after ? (next?.pageGap ?? s.endPageGap) : cell.pageGap
            store.dropPage(id, nth: nth, revision: revision, gap: gap)
            return true
        }
        if let (id, revision) = CombineDrag.parseFile(item) {
            let gap = after ? (next?.fileGap ?? s.endFileGap) : cell.fileGap
            store.dropFiles(id, revision: revision, gap: gap)
            return true
        }
        return false
    }

    // MARK: Paper

    private var pageSize: CGSize? {
        guard let page, let s = row.pageSizes[homeSafe: page], s.width > 0, s.height > 0, s.width.isFinite, s.height.isFinite else { return nil }
        return CGSize(width: CGFloat(s.width), height: CGFloat(s.height))
    }

    private var paperSize: CGSize {
        let pt = pageSize ?? CGSize(width: 612, height: 792)
        let s = min(fit.width / pt.width, fit.height / pt.height)
        return CGSize(width: pt.width * s, height: pt.height * s)
    }

    /// Why there is no thumbnail: an icon, its colour and the reason.
    private var why: (symbol: String, color: Color, reason: String)? {
        let store = model.home.combine
        if let lock = row.lock {
            return (Symbols.name(for: "lock"), .secondary, lock == .open ? String(localized: "Password-protected") : String(localized: "Its security settings don't allow copying pages"))
        }
        if let problem = row.problem { return (Symbols.name(for: "circle-x"), Palette.danger, problem) }
        if let error = row.rangeError, cell.page == nil { return (Symbols.name(for: "circle-x"), Palette.danger, error) }
        guard let page, page < Int(row.pages), pageSize != nil else { return (Symbols.name(for: "eye-off"), .secondary, String(localized: "No preview")) }
        if let failure = store.thumbnails.failure(group: row.group, page: UInt32(page), side: thumbSide) {
            return (Symbols.name(for: "triangle-alert"), Palette.warning, String(localized: "Preview unavailable: \(failure)"))
        }
        return nil
    }

    private var thumbSide: UInt32 {
        let side = max(paperSize.width, paperSize.height) * displayScale
        // Rounded up to steps of 64 px, so a small zoom change reuses the render.
        return UInt32((side / 64).rounded(.up) * 64)
    }

    private var paper: some View {
        let store = model.home.combine
        let size = paperSize
        return ZStack(alignment: .bottom) {
            if cell.page == nil, takes > 1 {
                ForEach([6.0, 3.0], id: \.self) { d in
                    Rectangle().fill(.white).frame(width: size.width, height: size.height)
                        .overlay(Rectangle().strokeBorder(Palette.separator))
                        .offset(x: d, y: -d)
                }
            }
            ZStack {
                Rectangle().fill(.white)
                if let why {
                    Image(icon: why.symbol).font(.system(size: 24)).foregroundStyle(why.color)
                } else if let page, let image = store.thumbnails.image(id: row.id, group: row.group, page: UInt32(page), side: thumbSide) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                }
            }
            .frame(width: size.width, height: size.height)
            .overlay(Rectangle().strokeBorder(Palette.separator))
            .shadow(color: Palette.pageShadow, radius: 1.5, y: 1.5)
            .overlay(alignment: .topTrailing) {
                if cell.page == nil, !row.notes.isEmpty || row.twice, why == nil || why?.symbol == Symbols.name(for: "eye-off") {
                    Image(icon: Symbols.name(for: "triangle-alert"))
                        .font(.system(size: 12)).foregroundStyle(Palette.warning)
                        .padding(3)
                        .background(Palette.content, in: Circle())
                        .offset(x: 8, y: -8)
                }
            }
        }
    }

    // MARK: Labels

    private var labels: some View {
        VStack(spacing: 2) {
            if let p = cell.page {
                Text("Page \(p.page + 1)").font(Typography.bodyEmphasis)
                Text(row.name).font(Typography.secondary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else {
                Text(row.name).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle)
                if !row.range.trimmingCharacters(in: .whitespaces).isEmpty {
                    if let k = row.taken {
                        Text("Pages: \(k) of \(row.pages)").font(Typography.secondary).foregroundStyle(.secondary)
                    } else {
                        Text("Check the pages").font(Typography.secondary).foregroundStyle(Palette.danger)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private var pagesText: String {
        if let p = cell.page { return String(localized: "Page \(p.page + 1) of \(row.pages)") }
        return HomeFormat.pages(Int(row.pages))
    }

    private var accessibilityName: String {
        if let p = cell.page { return String(localized: "Page \(p.page + 1) · \(row.name)") }
        return row.name
    }

    private var tooltip: String {
        var lines: [String]
        if let p = cell.page {
            lines = [row.name, String(localized: "Page \(p.page + 1)")]
        } else {
            lines = [row.name, String(localized: "\(pagesText) · \(HomeFormat.size(row.size))")]
        }
        if let why { lines.append(why.reason) }
        lines += row.notes
        if row.twice { lines.append(String(localized: "Added more than once")) }
        if cell.page == nil, row.rangeError != nil { lines.append(String(localized: "Switch to List view to change the pages it takes.")) }
        return lines.joined(separator: "\n")
    }

    // MARK: Actions

    private struct CardAction: Identifiable {
        let id: String
        let symbol: String
        let label: String
        let run: () -> Void
    }

    /// Expand (or, on a page, collapse), remove (the file, or the page), show large.
    private var actions: [CardAction] {
        let store = model.home.combine
        var out: [CardAction] = []
        if cell.page == nil, row.expandable {
            out.append(CardAction(id: "expand", symbol: Symbols.name(for: "maximize-2"), label: String(localized: "Expand")) { store.expand(row.id, true) })
        }
        if let p = cell.page {
            out.append(CardAction(id: "collapse", symbol: Symbols.name(for: "minimize-2"), label: String(localized: "Collapse")) { store.expand(row.id, false) })
            out.append(CardAction(id: "remove", symbol: Symbols.name(for: "trash-2"), label: String(localized: "Remove page")) { store.remove(page: row.id, nth: p.nth) })
        } else {
            out.append(CardAction(id: "remove", symbol: Symbols.name(for: "trash-2"), label: String(localized: "Remove \(row.name)")) { store.remove(file: row.id) })
        }
        if why == nil, row.previewable {
            let at = Int(cell.page?.nth ?? 0)
            out.append(CardAction(id: "preview", symbol: Symbols.name(for: "search"), label: String(localized: "Preview")) { store.preview = (row.id, at) })
        }
        return out
    }

    private var hoverBar: some View {
        HStack(spacing: 2) {
            ForEach(actions) { action in
                IconButton(action.symbol, help: LocalizedStringKey(action.label), size: Metrics.headerButton, symbolSize: 12, action: action.run)
                    .accessibilityLabel(action.label)
            }
        }
        .padding(4)
        .background(Palette.content, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.separator))
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
    }

    @ViewBuilder private var menu: some View {
        ForEach(actions.reversed()) { action in
            Button { action.run() } label: { Label(action.label, icon: action.symbol) }
        }
        if row.lock != nil {
            Button { model.home.combine.askPassword(for: row.id, from: .card(row.id)) } label: { Label("Unlock…", icon: Symbols.name(for: "lock-open")) }
        }
    }
}

/// Which sides of a page card meet the next card of the same expanded file on its row.
struct CombineBand: Equatable {
    var leading: Bool
    var trailing: Bool
}

enum CardDragPhase {
    case over, left, ended
}

/// A card or page dragged over a card: a bar on the side it would go, and the move on release.
private struct CardDropDelegate: DropDelegate {
    let width: CGFloat
    @Binding var edge: HorizontalEdge?
    let over: (CGPoint, CardDragPhase) -> Void
    let perform: @MainActor (String, Bool) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        edge = info.location.x > width / 2 ? .trailing : .leading
        over(info.location, .over)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        edge = nil
        over(info.location, .left)
    }

    func performDrop(info: DropInfo) -> Bool {
        let after = info.location.x > width / 2
        edge = nil
        over(info.location, .ended)
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String else { return }
            Task { @MainActor in perform(text, after) }
        }
        return true
    }
}

/// The file a card's magnifier opened, shown large: one page at a time, flipped with the
/// buttons or ← →; Esc or Close closes it (`card.rs` `preview`).
struct CombinePreviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let store = model.home.combine
        if let preview = store.preview, let row = store.rows.first(where: { $0.id == preview.id && $0.lock == nil && $0.problem == nil }), !row.pagesTaken.isEmpty {
            let n = row.pagesTaken.count
            let at = min(preview.at, n - 1)
            let page = row.pagesTaken[at]
            let size = sheetSize(row)
            DialogScaffold(symbol: Symbols.name(for: "file-search"), title: row.name,
                           subtitle: String(localized: "Page \(at + 1) of \(n). Use the arrow keys to turn pages."), width: size.width) {
                PreviewPage(row: row, page: page)
                    .padding(.horizontal, DialogMetrics.inset)
                    .padding(.bottom, 16)
            } footer: {
                IconButton(Symbols.name(for: "chevron-left"), help: "Previous page", size: 30) { store.preview = (row.id, max(at - 1, 0)) }
                    .disabled(at == 0)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                IconButton(Symbols.name(for: "chevron-right"), help: "Next page", size: 30) { store.preview = (row.id, min(at + 1, n - 1)) }
                    .disabled(at + 1 >= n)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"), cancel: { dismiss() }, primary: { dismiss() })
            }
            .frame(height: size.height)
            .onKeyPress(.escape) { dismiss(); return .handled }
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { store.preview = nil }
        }
    }

    /// Sized to the pages it shows, as large as fits inside the window it is attached to (a sheet
    /// leaves the parent window main, so `mainWindow` is that window). One size for every page
    /// of the file, so flipping pages doesn't resize the sheet.
    private func sheetSize(_ row: CombineRow) -> CGSize {
        let parent = (NSApp.mainWindow ?? NSApp.keyWindow)?.contentLayoutRect.size ?? CGSize(width: 1100, height: 760)
        let limit = CGSize(width: max(320, parent.width - 80), height: max(300, parent.height - 60))
        // Insets 20 + page inset 8; header 72 + content bottom 16 + page inset 8 + footer 58.
        let chrome = CGSize(width: 40 + 8, height: 154)
        let room = CGSize(width: max(1, limit.width - chrome.width), height: max(1, limit.height - chrome.height))
        let pages = row.pagesTaken.map { row.pageSizes[homeSafe: Int($0)].map { CGSize(width: CGFloat($0.width), height: CGFloat($0.height)) } ?? CGSize(width: 612, height: 792) }
        var fit = CGSize.zero
        for pt in pages where pt.width > 0 && pt.height > 0 {
            let s = min(room.width / pt.width, room.height / pt.height)
            fit.width = max(fit.width, pt.width * s)
            fit.height = max(fit.height, pt.height * s)
        }
        if fit == .zero { fit = room }
        return CGSize(width: min(limit.width, max(320, fit.width + chrome.width)), height: min(limit.height, max(300, fit.height + chrome.height)))
    }
}

private struct PreviewPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let row: CombineRow
    let page: UInt32

    var body: some View {
        let store = model.home.combine
        GeometryReader { geo in
            let pt = row.pageSizes[homeSafe: Int(page)].map { CGSize(width: CGFloat($0.width), height: CGFloat($0.height)) } ?? CGSize(width: 612, height: 792)
            let s = min((geo.size.width - 8) / pt.width, (geo.size.height - 8) / pt.height)
            let size = CGSize(width: pt.width * s, height: pt.height * s)
            let side = UInt32((max(size.width, size.height) * displayScale / 64).rounded(.up) * 64)
            ZStack {
                Rectangle().fill(.white)
                if let failure = store.thumbnails.failure(group: row.group, page: page, side: min(side, 2048)) {
                    Text("Preview unavailable: \(failure)").font(Typography.body).foregroundStyle(.secondary)
                } else if let image = store.thumbnails.image(id: row.id, group: row.group, page: page, side: min(side, 2048)) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                }
            }
            .frame(width: size.width, height: size.height)
            .overlay(Rectangle().strokeBorder(Palette.separator))
            .shadow(color: Palette.pageShadow, radius: 2, y: 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
