import AppKit
import SwiftUI

/// What a page overlay needs to place itself: the page, its size and the point → view mapping.
struct PageContext {
    let tab: DocumentTab
    let page: Int
    /// The page's displayed size in PDF points (after rotation).
    let pointSize: CGSize
    /// View points per PDF point.
    let scale: CGFloat
    /// The view rotation in quarter turns clockwise (0–3); `pointSize` is already rotated.
    var rotation: Int = 0
    /// The page's size in PDF points before the view rotation.
    var unrotatedSize: CGSize = .zero

    private var base: CGSize { unrotatedSize == .zero ? pointSize : unrotatedSize }

    /// Map a PDF user-space point (origin bottom-left, unrotated page) to the page view (origin
    /// top-left), following the view rotation (X01).
    func toView(_ p: CGPoint) -> CGPoint {
        let w = base.width * scale, h = base.height * scale
        let u = CGPoint(x: p.x * scale, y: (base.height - p.y) * scale)
        switch ((rotation % 4) + 4) % 4 {
        case 1: return CGPoint(x: h - u.y, y: u.x)
        case 2: return CGPoint(x: w - u.x, y: h - u.y)
        case 3: return CGPoint(x: u.y, y: w - u.x)
        default: return u
        }
    }

    /// Map a PDF rectangle [x0, y0, x1, y1] to the page view.
    func toView(rect r: [Float]) -> CGRect {
        guard r.count == 4 else { return .zero }
        let a = toView(CGPoint(x: CGFloat(r[0]), y: CGFloat(r[1])))
        let b = toView(CGPoint(x: CGFloat(r[2]), y: CGFloat(r[3])))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// Map a page-view point back to PDF user space (the inverse of `toView`).
    func toPDF(_ p: CGPoint) -> CGPoint {
        let w = base.width * scale, h = base.height * scale
        let u: CGPoint
        switch ((rotation % 4) + 4) % 4 {
        case 1: u = CGPoint(x: p.y, y: h - p.x)
        case 2: u = CGPoint(x: w - p.x, y: h - p.y)
        case 3: u = CGPoint(x: w - p.y, y: p.x)
        default: u = p
        }
        return CGPoint(x: u.x / scale, y: base.height - u.y / scale)
    }
}

/// The page canvas: pages on the pasteboard, laid out by the tab's layout, zoom and fit. Page
/// positions are computed exactly (`CanvasLayout`), and only the rows near the visible area exist
/// as views, so long documents scroll and jump exactly.
struct DocumentCanvas: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    /// Canvases in the same group scroll together (Compare side by side).
    var scrollSync: ScrollSync? = nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.panelInsets) private var insets
    @State private var viewport: CGSize = .zero
    /// The rows that exist as views, and the row at the top of the view.
    @State private var visible = Visible(rows: 0..<0, top: 0)
    @State private var pinchBase: Double?
    /// The canvas's AppKit scroll view, for exact scrolling.
    @State private var scrollHandle = ScrollViewHandle()
    /// Where the pinch started, in viewport points: the point that stays under the fingers.
    @State private var pinchAnchor: CGPoint?
    /// The scroll origin when the pinch started.
    @State private var pinchOrigin: CGPoint = .zero
    /// While pinching, the pages are only scaled on screen (around the fingers) by this much; the
    /// real zoom, layout and sharp pictures follow once, when the pinch ends.
    @State private var liveScale: CGFloat = 1
    /// Set when a zoom change has already placed the view itself (the end of a pinch).
    @State private var zoomPlaced = false
    /// Set while a resize places the view itself.
    @State private var resizing = false
    /// Set for the moment a page change takes: a zoom change that comes with it (fit width follows
    /// the page's size) puts that page's top at the top.
    @State private var navigating = false
    /// The page the scrolling itself made current (so it isn't treated as a jump).
    @State private var scrolledPage: Int?
    /// The latest placement; an older one stops applying itself.
    @State private var placeGeneration = UUID()
    /// The canvas takes keyboard focus when a document shows, so single-key tool shortcuts work
    /// and the rail's page field doesn't capture typing (K03).
    @FocusState private var canvasFocused: Bool

    struct Visible: Equatable {
        var rows: Range<Int>
        var top: Int
        /// The visible content, rounded out to 128 points (so deep-zoom tiles follow scrolling
        /// without a request for every pixel).
        var rect: CGRect = .zero
    }

    var body: some View {
        let layout = layout(zoom: CGFloat(effectiveZoom))
        GeometryReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                pages(layout)
                    .scaleEffect(liveScale, anchor: liveAnchor(layout))
                    .background { if let scrollSync { ScrollSyncAttachment(group: scrollSync) } }
                    .background { ScrollViewProbe(handle: scrollHandle) }
            }
            .scrollIndicators(.automatic)
            .background(Palette.pasteboard)
            .onScrollGeometryChange(for: Visible.self) { geometry in
                visibleState(layout, rect: geometry.visibleRect)
            } action: { _, new in
                visible = new
                followScroll(layout, top: new.top)
            }
            .onAppear {
                viewport = proxy.size
                navigate(to: tab.currentPage)
            }
            .onChange(of: proxy.size) { _, new in keepTopStill(newViewport: new) }
            .onChange(of: tab.currentPage) { _, page in
                if page == scrolledPage { return }
                navigate(to: page)
            }
            .onChange(of: tab.scrollRequest) { _, request in
                guard let request else { return }
                let layout = self.layout(zoom: CGFloat(effectiveZoom))
                if let row = layout.rowIndex(containing: request.page) {
                    let y = layout.y(row: row, fraction: request.fraction) - request.fraction * viewport.height
                    place(y: y, x: nil)
                }
                tab.scrollRequest = nil
            }
        }
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    if pinchBase == nil {
                        pinchBase = effectiveZoom
                        pinchAnchor = CGPoint(x: value.startAnchor.x * viewport.width, y: value.startAnchor.y * viewport.height)
                        pinchOrigin = scrollHandle.view?.contentView.bounds.origin ?? .zero
                    }
                    let base = pinchBase ?? 1
                    let target = Self.clampZoom(base * value.magnification)
                    liveScale = CGFloat(target / base)
                    tab.displayedZoom = target
                }
                .onEnded { value in
                    endPinch(magnification: value.magnification)
                }
        )
        .onChange(of: visible) { _, _ in requestVisible() }
        .onChange(of: effectiveZoom, initial: true) { old, zoom in
            tab.displayedZoom = zoom
            requestVisible()
            if zoomPlaced {
                zoomPlaced = false
                return
            }
            // A resize places the view itself (`keepTopStill`).
            guard old != zoom, !resizing else { return }
            if navigating {
                // A page change that also changes the zoom: that page's top at the top.
                navigate(to: tab.currentPage)
                return
            }
            // Buttons and keys: the content at the centre stays put.
            let origin = scrollHandle.view?.contentView.bounds.origin ?? .zero
            keepStill(anchor: CGPoint(x: viewport.width / 2, y: viewport.height / 2), origin: origin,
                      oldZoom: CGFloat(old), newZoom: CGFloat(zoom))
        }
        .onChange(of: tab.revision) { _, _ in requestVisible() }
        .focusable()
        .focusEffectDisabled()
        .focused($canvasFocused)
        .onAppear { canvasFocused = true }
        .onChange(of: tab.id) { _, _ in canvasFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Document pages"))
    }

    // MARK: Layout

    private var gap: CGFloat { tab.showGaps ? Metrics.pageGap : 2 }

    /// The zoom actually used, resolving Fit Width / Fit Page against the viewport.
    var effectiveZoom: Double {
        let leading = (model.mode == .read ? 0 : Metrics.hotbarClearance) + insets.leading + insets.trailing
        let available = CGSize(width: max(100, viewport.width - 2 * Metrics.canvasMargin - leading - 16), height: max(100, viewport.height - 2 * Metrics.canvasMargin))
        let size = tab.pageSize(tab.currentPage)
        let columns: CGFloat = tab.layout.isTwoUp ? 2 : 1
        let rowWidth = size.width * columns + (columns - 1) * gap
        switch tab.fit {
        case .none: return tab.zoom
        case .width, .visible: return Double(available.width / max(rowWidth, 1))
        case .page: return Double(min(available.width / max(rowWidth, 1), available.height / max(size.height, 1)))
        }
    }

    /// Rows of page indices for the layout (two-up pairs, optional cover page).
    private var rows: [[Int]] {
        let count = tab.pageCount
        guard tab.layout.isTwoUp else {
            if tab.layout.isContinuous { return (0..<count).map { [$0] } }
            return count > 0 ? [[tab.currentPage]] : []
        }
        var result: [[Int]] = []
        var i = 0
        if tab.coverPage, count > 0 { result.append([0]); i = 1 }
        while i < count { result.append(Array(i..<min(i + 2, count))); i += 2 }
        if tab.layout.isContinuous { return result }
        return result.first { $0.contains(tab.currentPage) }.map { [$0] } ?? []
    }

    /// Every page's place at `zoom` in the current viewport.
    private func layout(zoom: CGFloat) -> CanvasLayout {
        CanvasLayout.make(
            rows: rows, pageSize: { tab.pageSize($0) }, zoom: zoom, gap: gap, margin: Metrics.canvasMargin,
            leading: Metrics.canvasMargin + insets.leading + (model.mode == .read ? 0 : Metrics.hotbarClearance),
            trailing: Metrics.canvasMargin + insets.trailing, viewport: viewport)
    }

    private func pages(_ layout: CanvasLayout) -> some View {
        let zoom = CGFloat(effectiveZoom)
        let shown = visible.rows.clamped(to: 0..<layout.rows.count)
        return ZStack(alignment: .topLeading) {
            Color.clear.frame(width: layout.contentSize.width, height: layout.contentSize.height)
            ForEach(Array(shown), id: \.self) { index in
                let row = layout.rows[index]
                ForEach(Array(zip(row.pages, row.pageFrames)), id: \.0) { page, frame in
                    PageView(tab: tab, page: page, zoom: zoom, displayScale: displayScale)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .frame(width: layout.contentSize.width, height: layout.contentSize.height, alignment: .topLeading)
    }

    /// The rows to create for `rect` (a screen above and below, for smooth scrolling) and the
    /// row at the top (the last row once the end is reached).
    private func visibleState(_ layout: CanvasLayout, rect: CGRect) -> Visible {
        let rows = layout.visibleRows(in: rect, buffer: max(rect.height, 400))
        let atEnd = rect.maxY >= layout.contentSize.height - 1 && rect.minY > 0
        let top = atEnd ? max(layout.rows.count - 1, 0) : layout.rowIndex(atY: rect.minY + min(rect.height * 0.25, 120))
        let q: CGFloat = 128
        let rounded = CGRect(x: (rect.minX / q).rounded(.down) * q, y: (rect.minY / q).rounded(.down) * q,
                             width: ((rect.maxX / q).rounded(.up) - (rect.minX / q).rounded(.down)) * q,
                             height: ((rect.maxY / q).rounded(.up) - (rect.minY / q).rounded(.down)) * q)
        return Visible(rows: rows, top: top, rect: rounded)
    }

    /// Scrolling makes the row at the top current.
    private func followScroll(_ layout: CanvasLayout, top: Int) {
        guard tab.layout.isContinuous, layout.rows.indices.contains(top), !navigating,
              let first = layout.rows[top].pages.first, !layout.rows[top].pages.contains(tab.currentPage) else { return }
        scrolledPage = first
        tab.go(to: first, recordHistory: false)
    }

    // MARK: Placing the view (exact: every position is known)

    /// Show `page`'s row at the top.
    private func navigate(to page: Int) {
        navigating = true
        let layout = self.layout(zoom: CGFloat(effectiveZoom))
        if let row = layout.rowIndex(containing: page) {
            place(y: layout.rows[row].frame.minY - Metrics.canvasMargin / 2, x: nil)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            navigating = false
        }
    }

    nonisolated static func clampZoom(_ zoom: Double) -> Double { min(max(zoom, 0.08), 64) }

    /// The point the live pinch scales around: the content under the fingers, as a fraction of the
    /// content.
    private func liveAnchor(_ layout: CanvasLayout) -> UnitPoint {
        guard let anchor = pinchAnchor else { return .center }
        return UnitPoint(x: (pinchOrigin.x + anchor.x) / max(layout.contentSize.width, 1),
                         y: (pinchOrigin.y + anchor.y) / max(layout.contentSize.height, 1))
    }

    /// The pinch ends: the real zoom takes over from the on-screen scaling in one step, with the
    /// view placed so the content under the fingers stays exactly there.
    private func endPinch(magnification: CGFloat) {
        defer {
            pinchBase = nil
            pinchAnchor = nil
        }
        guard let base = pinchBase, let anchor = pinchAnchor else { return }
        let target = Self.clampZoom(base * magnification)
        guard abs(target - base) > 0.0001 else {
            liveScale = 1
            return
        }
        keepStill(anchor: anchor, origin: pinchOrigin, oldZoom: CGFloat(base), newZoom: CGFloat(target))
        zoomPlaced = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            tab.fit = .none
            tab.zoom = target
            liveScale = 1
        }
    }

    /// After a zoom change, put the content that was at `anchor` (viewport points, with the view at
    /// `origin` before the change) back there. The scroll view applies it as the content takes its
    /// new size, so the change shows in one step.
    private func keepStill(anchor: CGPoint, origin: CGPoint, oldZoom: CGFloat, newZoom: CGFloat) {
        guard oldZoom > 0, newZoom > 0 else { return }
        let after = layout(zoom: newZoom)
        let target = CanvasLayout.anchoredOrigin(before: layout(zoom: oldZoom), after: after, origin: origin,
                                                 anchor: anchor, ratio: newZoom / oldZoom)
        let clamped = after.clamped(target, viewport: viewport)
        scrollHandle.pendingOrigin = clamped
        place(y: clamped.y, x: clamped.x)
    }

    /// A resize (window, full screen, panels) keeps the content at the top of the view still,
    /// whether or not the zoom changes with it (fit width does).
    private func keepTopStill(newViewport: CGSize) {
        guard let scrollView = scrollHandle.view, viewport != .zero else {
            viewport = newViewport
            return
        }
        let spot = layout(zoom: CGFloat(effectiveZoom)).spot(atY: scrollView.contentView.bounds.origin.y)
        resizing = true
        viewport = newViewport
        Task { @MainActor in
            await Task.yield()
            let after = layout(zoom: CGFloat(effectiveZoom))
            place(y: after.y(row: spot.row, fraction: spot.fraction), x: nil)
            try? await Task.sleep(for: .milliseconds(250))
            resizing = false
        }
    }

    /// Scroll to content point (`x` nil: keep the horizontal position), once the content has its
    /// new size: applied over the next few frames until it holds.
    private func place(y: CGFloat, x: CGFloat?) {
        let generation = UUID()
        placeGeneration = generation
        Task { @MainActor in
            for delay in [0, 16, 60] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) } else { await Task.yield() }
                guard placeGeneration == generation, let scrollView = scrollHandle.view else { return }
                let keepX = scrollView.contentView.bounds.origin.x
                scrollHandle.scroll(to: CGPoint(x: x ?? keepX, y: y))
            }
            // The content has its size: from now on scrolling is the reader's again.
            if placeGeneration == generation { scrollHandle.pendingOrigin = nil }
        }
    }

    /// Whole pages at a size that stays light (`PageRenderer.baseScale`), then, where that's not
    /// sharp enough for the zoom, tiles of the visible part at the exact scale.
    private func requestVisible() {
        let zoom = CGFloat(effectiveZoom)
        let layout = self.layout(zoom: zoom)
        let shown = visible.rows.clamped(to: 0..<layout.rows.count)
        let scale = tileScale
        // Visible pages first, then the ones beyond in the order the reader is going.
        let order = shown.flatMap { layout.rows[$0].pages }.sorted { abs($0 - tab.currentPage) < abs($1 - tab.currentPage) }
        // Pages with no picture yet first get a quick small one, so none shows blank while the
        // sharp ones render.
        let quick = order.filter { tab.renderer.anyImage(page: $0) == nil }.map { ($0, PageRenderer.quickScale) }
        tab.renderer.request(pageScales: quick + order.map { ($0, PageRenderer.baseScale(for: tab.pageSize($0), wanted: scale)) }, client: "canvas")
        // Tiles: the visible part of each visible page whose whole-page picture is coarser.
        var cells: [(page: Int, column: Int, row: Int, pixelSize: CGSize, distance: CGFloat)] = []
        let size = CGFloat(PageRenderer.tileSize)
        let margin: CGFloat = 256
        let area = visible.rect.insetBy(dx: -margin, dy: -margin)
        for index in shown {
            let row = layout.rows[index]
            for (page, frame) in zip(row.pages, row.pageFrames) {
                guard PageRenderer.baseScale(for: tab.pageSize(page), wanted: scale) < scale - 0.01 else { continue }
                let local = frame.intersection(area).offsetBy(dx: -frame.minX, dy: -frame.minY)
                guard !local.isNull, local.width > 0, local.height > 0 else { continue }
                let unrotated = PageGeometry.unrotate(local, in: frame.size, quarterTurns: tab.viewRotation)
                let factor = CGFloat(scale) / zoom
                let pixels = CGRect(x: unrotated.minX * factor, y: unrotated.minY * factor,
                                    width: unrotated.width * factor, height: unrotated.height * factor)
                let full = PageGeometry.unrotatedSize(frame.size, quarterTurns: tab.viewRotation)
                let pixelSize = CGSize(width: full.width * factor, height: full.height * factor)
                let columns = Int((pixels.minX / size).rounded(.down))...Int(((pixels.maxX - 1) / size).rounded(.down))
                let rowsRange = Int((pixels.minY / size).rounded(.down))...Int(((pixels.maxY - 1) / size).rounded(.down))
                // A tile's distance from the middle of the view, for the order (in view points).
                let middle = CGPoint(x: visible.rect.midX - frame.minX, y: visible.rect.midY - frame.minY)
                for r in rowsRange where r >= 0 {
                    for c in columns where c >= 0 {
                        let centre = CGPoint(x: (CGFloat(c) + 0.5) * size / factor, y: (CGFloat(r) + 0.5) * size / factor)
                        cells.append((page, c, r, pixelSize, hypot(centre.x - middle.x, centre.y - middle.y)))
                    }
                }
            }
        }
        // Nearest the middle of the view first.
        let ordered = cells.sorted { $0.distance < $1.distance }.prefix(96).map { ($0.page, $0.column, $0.row, $0.pixelSize) }
        tab.renderer.requestTiles(Array(ordered), scale: scale)
        tab.renderer.trim(around: tab.currentPage)
        tab.renderer.trimTiles(keeping: scale)
    }

    /// Device pixels per PDF point for the zoom (bucketed so small changes reuse rasters).
    private var tileScale: Float {
        let raw = effectiveZoom * Double(displayScale)
        let bucket = (raw * 8).rounded() / 8
        return Float(min(max(bucket, 0.25), 200))
    }
}

/// One page: its raster (or a placeholder) plus every registered page overlay.
struct PageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    private var darkPages: Bool { Preferences.shared.darkPages && colorScheme == .dark }
    let tab: DocumentTab
    let page: Int
    let zoom: CGFloat
    let displayScale: CGFloat

    var body: some View {
        let size = tab.pageSize(page)
        let viewSize = CGSize(width: size.width * zoom, height: size.height * zoom)
        let quarterTurned = tab.viewRotation % 2 != 0
        let context = PageContext(
            tab: tab, page: page, pointSize: size, scale: zoom, rotation: tab.viewRotation,
            unrotatedSize: quarterTurned ? CGSize(width: size.height, height: size.width) : size)
        let unrotated = quarterTurned ? CGSize(width: viewSize.height, height: viewSize.width) : viewSize
        ZStack(alignment: .topLeading) {
            Rectangle().fill(darkPages ? Palette.darkPage : .white)
            // The page in its own orientation: the whole-page picture, then any sharper tiles,
            // turned together by the view rotation.
            ZStack(alignment: .topLeading) {
                if let image = currentImage {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: unrotated.width, height: unrotated.height)
                        // A sharper raster of the same page replaces the old one in place. Left to the
                        // default, a swap inside an animated change (the page resizing as a panel
                        // opens) blended the two full-page images on the CPU in every frame.
                        .contentTransition(.identity)
                }
                ForEach(tab.renderer.tiles(page: page), id: \.rect.debugDescription) { tile in
                    let k = zoom / CGFloat(tile.scale)
                    Image(decorative: tile.image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: tile.rect.width * k, height: tile.rect.height * k)
                        .offset(x: tile.rect.minX * k, y: tile.rect.minY * k)
                }
            }
            .frame(width: unrotated.width, height: unrotated.height, alignment: .topLeading)
            .rotationEffect(.degrees(Double(tab.viewRotation) * 90))
            .frame(width: viewSize.width, height: viewSize.height)
            // Dark pages (Settings ▸ Appearance or View menu): white turns dark, hues stay put.
            .modifier(DarkPageColors(on: darkPages))
            ForEach(model.router.pageOverlays, id: \.key) { overlay in
                overlay.make(context)
            }
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .clipped()
        .onContinuousHover { phase in
            if case .active(let p) = phase { PagePointer.shared.last = (tab.id, page, p) }
        }
        .contextMenu { PageMenuItems(context: context) }
        .shadow(color: Preferences.shared.showPageEdgeShadows ? Palette.pageShadow : .clear, radius: 4, y: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Page \(tab.pageLabel(page))"))
        // VoiceOver reads the page's own text (fetched only while VoiceOver is on).
        .accessibilityValue(Text(PageSpeech.text(model: model, tab: tab, page: page)))
    }

    private var currentImage: CGImage? {
        _ = tab.renderer.generation
        let raw = Double(zoom * displayScale)
        let wanted = Float(min(max((raw * 8).rounded() / 8, 0.25), 200))
        let scale = PageRenderer.baseScale(for: tab.pageSize(page), wanted: wanted)
        return tab.renderer.image(page: page, scale: scale) ?? tab.renderer.anyImage(page: page)
    }
}

/// Where the pointer last was on a page (document, page, page-view point), so page right-click menu
/// items know where the click happened. Updated as the pointer moves over pages.
@MainActor
final class PagePointer {
    static let shared = PagePointer()
    var last: (document: UInt64, page: Int, point: CGPoint)?

    /// The pointer's last position on `context`'s page, in page-view points.
    func point(in context: PageContext) -> CGPoint? {
        guard let last, last.document == context.tab.id, last.page == context.page else { return nil }
        return last.point
    }
}

/// Every area's page right-click items, in registration order.
struct PageMenuItems: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    var body: some View {
        if !model.router.pageMenus.isEmpty { Divider() }
        ForEach(model.router.pageMenus, id: \.key) { menu in menu.make(context) }
    }
}

/// Scroll views that move together: scrolling one sets the others to the same offset (clamped to
/// their own content). AppKit's clip-view notifications, so it never fights SwiftUI's own
/// scroll position.
@MainActor
final class ScrollSync {
    static let compare = ScrollSync()

    private var members: [ObjectIdentifier: (view: WeakScrollView, token: NSObjectProtocol)] = [:]
    private var syncing = false

    final class WeakScrollView {
        weak var view: NSScrollView?
        init(_ view: NSScrollView) { self.view = view }
    }

    func add(_ scrollView: NSScrollView) {
        let key = ObjectIdentifier(scrollView)
        guard members[key] == nil else { return }
        scrollView.contentView.postsBoundsChangedNotifications = true
        let token = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self, weak scrollView] _ in
            MainActor.assumeIsolated {
                if let scrollView { self?.follow(scrollView) }
            }
        }
        members[key] = (WeakScrollView(scrollView), token)
        prune()
    }

    func remove(_ scrollView: NSScrollView) {
        if let member = members.removeValue(forKey: ObjectIdentifier(scrollView)) {
            NotificationCenter.default.removeObserver(member.token)
        }
    }

    private func prune() {
        for (key, member) in members where member.view.view == nil {
            NotificationCenter.default.removeObserver(member.token)
            members.removeValue(forKey: key)
        }
    }

    private func follow(_ source: NSScrollView) {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        let origin = source.contentView.bounds.origin
        for member in members.values {
            guard let other = member.view.view, other !== source, let document = other.documentView else { continue }
            let clip = other.contentView.bounds.size
            let limit = CGPoint(x: max(document.frame.width - clip.width, 0), y: max(document.frame.height - clip.height, 0))
            let target = CGPoint(x: min(max(origin.x, 0), limit.x), y: min(max(origin.y, 0), limit.y))
            guard target != other.contentView.bounds.origin else { continue }
            other.contentView.scroll(to: target)
            other.reflectScrolledClipView(other.contentView)
        }
    }
}

/// Joins the enclosing scroll view to a `ScrollSync` group while it is on screen.
struct ScrollSyncAttachment: NSViewRepresentable {
    let group: ScrollSync

    final class Probe: NSView {
        var group: ScrollSync?
        private weak var joined: NSScrollView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                if let joined { group?.remove(joined) }
                joined = nil
            } else if let scrollView = enclosingScrollView {
                joined = scrollView
                group?.add(scrollView)
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.group = group
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) { nsView.group = group }
}

/// A weak reference to a canvas's AppKit scroll view.
@MainActor
final class ScrollViewHandle {
    weak var view: NSScrollView? {
        didSet { watchDocument() }
    }

    /// Where the view must be once the content takes its new size (a zoom). Applied the moment the
    /// content's frame changes, inside the same layout pass, so no frame is ever drawn at the new
    /// size from the old position (which made zooming jump about).
    var pendingOrigin: CGPoint?
    private weak var watched: NSView?
    private var token: NSObjectProtocol?

    private func watchDocument() {
        guard let document = view?.documentView, document !== watched else { return }
        if let token { NotificationCenter.default.removeObserver(token) }
        watched = document
        document.postsFrameChangedNotifications = true
        // queue nil: delivered synchronously while AppKit lays the content out.
        token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: document, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPending() }
        }
    }

    private func applyPending() {
        guard let pendingOrigin else { return }
        scroll(to: pendingOrigin)
    }

    /// Scroll to `origin`, clamped to the content.
    func scroll(to origin: CGPoint) {
        watchDocument()
        guard let view, let document = view.documentView else { return }
        let clip = view.contentView.bounds.size
        let limit = CGPoint(x: max(document.frame.width - clip.width, 0), y: max(document.frame.height - clip.height, 0))
        let target = CGPoint(x: min(max(origin.x, 0), limit.x), y: min(max(origin.y, 0), limit.y))
        view.contentView.scroll(to: target)
        view.reflectScrolledClipView(view.contentView)
    }
}

/// Finds the enclosing scroll view and hands it to a `ScrollViewHandle`.
struct ScrollViewProbe: NSViewRepresentable {
    let handle: ScrollViewHandle

    final class Probe: NSView {
        var handle: ScrollViewHandle?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            handle?.view = enclosingScrollView
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.handle = handle
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.handle = handle
        if handle.view == nil { handle.view = nsView.enclosingScrollView }
    }
}

/// Mapping between a page's view (turned by the view rotation) and its own orientation.
enum PageGeometry {
    /// The page's size before the view rotation.
    static func unrotatedSize(_ size: CGSize, quarterTurns: Int) -> CGSize {
        ((quarterTurns % 4) + 4) % 2 == 1 ? CGSize(width: size.height, height: size.width) : size
    }

    /// `rect` in the turned page (origin top left, page size `size`) as a rectangle of the page in
    /// its own orientation. The view turns the page clockwise by `quarterTurns`.
    static func unrotate(_ rect: CGRect, in size: CGSize, quarterTurns: Int) -> CGRect {
        let u = unrotatedSize(size, quarterTurns: quarterTurns)
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)].map { p -> CGPoint in
            switch ((quarterTurns % 4) + 4) % 4 {
            case 1: CGPoint(x: p.y, y: u.height - p.x)
            case 2: CGPoint(x: u.width - p.x, y: u.height - p.y)
            case 3: CGPoint(x: u.width - p.y, y: p.x)
            default: p
            }
        }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        return CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
    }
}

/// The text VoiceOver reads for a page, cached per document revision; nothing is fetched while
/// VoiceOver is off.
@MainActor
enum PageSpeech {
    private static var cache: [String: String] = [:]

    static func text(model: AppModel, tab: DocumentTab, page: Int) -> String {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return "" }
        let key = "\(tab.id)/\(tab.revision)/\(page)"
        if let text = cache[key] { return text }
        let text = (try? model.engine.pagePlainText(document: tab.id, page: UInt32(page))) ?? ""
        if cache.count > 64 { cache.removeAll() }
        let spoken = text.isEmpty ? String(localized: "No text on this page") : text
        cache[key] = spoken
        return spoken
    }
}

/// Inverts a page's colours and turns hues back, so white paper reads dark and colours keep
/// their meaning. Display only.
struct DarkPageColors: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on {
            content.colorInvert().hueRotation(.degrees(180))
        } else {
            content
        }
    }
}
