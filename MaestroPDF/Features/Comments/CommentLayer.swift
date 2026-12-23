import AppKit
import SwiftUI

/// What a press on the page is on (upstream `comments::hit`).
private enum CommentHit: Equatable {
    case none
    case body(CommentKey)
    case handle(CommentKey, Handle)
    case point(CommentKey, Int)
}

/// The comment layer over one page: hover and selection frames with their handles, live
/// previews of the tool being used, and every pointer gesture of the comment tools and the
/// Select tool (upstream `comments/input.rs` and `paint.rs`).
struct CommentLayer: View {
    let context: PageContext
    @Environment(AppModel.self) private var model

    @State private var press: Press?
    @State private var markPreview: [ViewRect] = []

    private struct Press {
        var start: CGPoint
        var hit: CommentHit
        var clickCount: Int
        var command: Bool
        var shift: Bool
        var dragging = false
    }

    private var tab: DocumentTab { context.tab }
    private var page: Int { context.page }
    private var store: CommentsStore { .shared }
    private var state: CommentDocState { store.state(tab) }
    private var actions: CommentActions { CommentActions(model: model, tab: tab) }

    /// The page's displayed size before View ▸ Rotate View (the bridge's view space).
    private var baseSize: CGSize {
        guard tab.summary.pages.indices.contains(page) else { return context.pointSize }
        let p = tab.summary.pages[page]
        return CGSize(width: CGFloat(p.width), height: CGFloat(p.height))
    }

    private var turns: Int { tab.viewRotation }

    private func o(_ p: ViewPoint) -> CGPoint { CommentGeometry.toOverlay(p, size: baseSize, quarterTurns: turns, scale: context.scale) }
    private func o(_ r: ViewRect) -> CGRect { CommentGeometry.toOverlay(r, size: baseSize, quarterTurns: turns, scale: context.scale) }
    private func v(_ p: CGPoint) -> ViewPoint { CommentGeometry.toView(p, size: baseSize, quarterTurns: turns, scale: context.scale) }

    private var tool: CommentTool? {
        if case .comment(let id) = model.quickTool { return CommentTool(command: id) }
        return nil
    }

    var body: some View {
        let listing = store.listing(tab, engine: model.engine)
        let items = (listing?.hidden ?? true) ? [] : (listing?.items ?? []).filter { Int($0.page) == page && $0.isComment && $0.subtype != "Popup" }
        let interactive = isInteractive
        // What the painting reads, read here so the layer redraws when it changes.
        let _ = (state.gesture, state.selected, state.also, state.hover?.at, state.flash, markPreview.count, store.generation, state.settling.count, tab.renderer.generation)
        ZStack(alignment: .topLeading) {
            Canvas { gc, _ in paint(gc, items: items) }
                .allowsHitTesting(false)
            composerAnchor
            hoverTip(items: items)
        }
        .frame(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)
        .contentShape(Rectangle())
        .gesture(pointer(items: items, allowed: listing?.allowed ?? false), including: interactive ? .all : .none)
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): state.hover = (page, v(p))
            case .ended: if state.hover?.page == page { state.hover = nil }
            }
        }
        .contextMenu {
            CommentContextMenu(model: model, tab: tab, page: page, items: items)
            // The shared page items (Add bookmark, Take a snapshot…) stay reachable over this layer.
            PageMenuItems(context: context)
        }
        .pointerStyle(cursor)
        .allowsHitTesting(interactive)
        .onChange(of: tab.renderer.generation) { _, _ in
            // The page's new raster draws the released drawings itself.
            if freshRaster, state.settling.contains(where: { $0.page == page }) { state.pageRendered(page) }
        }
        .onAppear {
            CommentKeys.install(model)
            CommentDebugLaunch.apply(model)
        }
    }

    private var isInteractive: Bool {
        if case .place = state.gesture { return true }
        switch model.quickTool {
        case .select, .comment: return true
        default: return false
        }
    }

    private var cursor: PointerStyle {
        if case .place = state.gesture { return .grabActive }
        guard let tool else { return .default }
        if tool == .caret || tool.selectsText { return .horizontalText }
        return .rectSelection
    }

    // MARK: Hit testing

    private func hit(_ p: CGPoint, items: [CommentItem]) -> CommentHit {
        let reachesBodies = tool == nil
        let reachesHandles = tool == nil || (tool.map { ($0.draws || $0.clicksPoints) && $0 != .eraser } ?? false)
        if reachesHandles, state.gesture == nil, let sel = state.selected, Int(sel.page) == page,
           let a = items.first(where: { $0.index == sel.index }), actions.allowed {
            if a.reshapable, tool == nil, let i = a.points.firstIndex(where: { distance(o($0), p) <= 7 }) {
                return .point(sel, i)
            }
            if a.resizable, let h = Handle.all.first(where: { distance(CommentGeometry.handlePoint(o(a.frame), $0), p) <= 7 }) {
                return .handle(sel, h)
            }
        }
        guard reachesBodies else { return .none }
        let top = items.filter { a in a.parts.contains { o($0).insetBy(dx: -3, dy: -3).contains(p) } }.max { $0.index < $1.index }
        return top.map { .body(CommentKey(page: $0.page, index: $0.index)) } ?? .none
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    private var pageRect: CGRect { CGRect(origin: .zero, size: CGSize(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)) }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), pageRect.maxX), y: min(max(p.y, 0), pageRect.maxY))
    }

    // MARK: Gestures

    private func pointer(items: [CommentItem], allowed: Bool) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if press == nil {
                    let flags = NSEvent.modifierFlags
                    press = Press(start: value.startLocation, hit: hit(value.startLocation, items: items), clickCount: NSApp.currentEvent?.clickCount ?? 1,
                                  command: flags.contains(.command), shift: flags.contains(.shift))
                }
                guard var p = press else { return }
                if !p.dragging, distance(value.startLocation, value.location) >= 3 {
                    p.dragging = true
                    press = p
                    beginDrag(p, items: items, allowed: allowed)
                }
                if p.dragging { continueDrag(to: value.location) }
            }
            .onEnded { value in
                guard let p = press else { return }
                press = nil
                if p.dragging {
                    endDrag(at: value.location, items: items)
                } else {
                    click(p, at: value.location, items: items, allowed: allowed)
                }
            }
    }

    private func beginDrag(_ p: Press, items: [CommentItem], allowed: Bool) {
        if case .place = state.gesture { return }
        let start = v(p.start)
        switch (tool, p.hit) {
        case (_, .point(let key, let i)) where allowed:
            if let a = items.first(where: { $0.index == key.index }) {
                state.gesture = .reshape(page: page, key: key, point: i, points: a.points, to: start)
            }
        case (_, .handle(let key, let h)) where allowed:
            state.gesture = .resize(page: page, key: key, handle: h, from: start, to: start)
        case (nil, .body(let key)):
            guard let a = items.first(where: { $0.index == key.index }), !a.isMarkup else { return }
            if !state.isSelected(key) {
                state.selectOnly(key)
            } else {
                if let previous = state.selected, previous != key { state.also.append(previous) }
                state.selected = key
                state.also.removeAll { $0 == key }
            }
            state.reveal = true
            if allowed { state.gesture = .move(page: page, key: key, from: start, to: start) }
        case (let t?, _) where allowed:
            if t.selectsText {
                state.gesture = .markText(page: page, tool: t, from: start, to: start)
                markPreview = []
            } else if t.draws || t == .callout || t == .textBox {
                state.gesture = .draw(page: page, tool: t, points: [start])
                state.clearSelection()
            }
        default:
            break
        }
    }

    private func continueDrag(to raw: CGPoint) {
        let shift = NSEvent.modifierFlags.contains(.shift)
        switch state.gesture {
        case .draw(let pg, let t, var points) where pg == page:
            let at = clamp(raw)
            if t.isFreehand {
                if let last = points.last, distance(o(last), at) < 1.5 { return }
                points.append(v(at))
            } else {
                let first = points.first.map { o($0) }
                let held = (t == .line || t == .arrow) ? CommentGeometry.held(first, at, shift: shift) : at
                points = Array(points.prefix(1)) + [v(held)]
            }
            state.gesture = .draw(page: pg, tool: t, points: points)
        case .markText(let pg, let t, let from, _) where pg == page:
            let to = v(clamp(raw))
            state.gesture = .markText(page: pg, tool: t, from: from, to: to)
            markPreview = (try? model.engine.commentTextSelection(document: tab.id, page: UInt32(page), from: from, to: to)) ?? []
        case .move(let pg, let key, let from, _) where pg == page:
            state.gesture = .move(page: pg, key: key, from: from, to: v(raw))
        case .resize(let pg, let key, let h, let from, _) where pg == page:
            state.gesture = .resize(page: pg, key: key, handle: h, from: from, to: v(raw))
        case .reshape(let pg, let key, let i, let points, _) where pg == page:
            state.gesture = .reshape(page: pg, key: key, point: i, points: points, to: v(clamp(raw)))
        default:
            break
        }
    }

    private func endDrag(at raw: CGPoint, items: [CommentItem]) {
        let shift = NSEvent.modifierFlags.contains(.shift)
        guard let gesture = state.gesture, gesture.page == page else { return }
        state.gesture = nil
        switch gesture {
        case .draw(_, let t, let points):
            switch t {
            case .eraser: actions.erase(page: page, path: points)
            case .textBox:
                guard let first = points.first, let last = points.last else { return }
                let r = CGRect(x: min(o(first).x, o(last).x), y: min(o(first).y, o(last).y), width: abs(o(first).x - o(last).x), height: abs(o(first).y - o(last).y))
                if r.width >= 6, r.height >= 6 {
                    let tl = v(CGPoint(x: r.minX, y: r.minY)), br = v(CGPoint(x: r.maxX, y: r.maxY))
                    let at = ViewPoint(x: min(tl.x, br.x), y: min(tl.y, br.y))
                    let to = ViewPoint(x: max(tl.x, br.x), y: max(tl.y, br.y))
                    state.composer = CommentComposer(page: page, at: at, kind: .textBox(to: to), text: "")
                } else {
                    state.composer = CommentComposer(page: page, at: first, kind: .textBox(to: nil), text: "")
                }
            case .callout:
                guard let point = points.first, let box = points.last, points.count >= 2, hypot(point.x - box.x, point.y - box.y) >= 8 else { return }
                state.composer = CommentComposer(page: page, at: point, kind: .callout(box: box), text: "")
            default:
                actions.addDrawn(page: page, tool: t, points: points)
            }
        case .markText(_, let t, let from, let to):
            markPreview = []
            if t == .replaceText {
                state.composer = CommentComposer(page: page, at: from, kind: .replace(to: to), text: "")
            } else {
                actions.addMarkup(page: page, tool: t, from: from, to: to)
            }
        case .move(_, let key, let from, let to):
            guard distance(o(from), o(to)) >= 2 else { return }
            let others = state.also.filter { Int($0.page) == page && $0 != key }
            actions.move([key] + others, dx: to.x - from.x, dy: to.y - from.y)
        case .resize(_, let key, let h, let from, let to):
            guard let a = items.first(where: { $0.index == key.index }) else { return }
            let r = resizedFrame(a, h, from: from, to: to, shift: shift)
            guard r.width >= 4, r.height >= 4 else { return }
            actions.resize(key, to: CommentGeometry.toView(r, size: baseSize, quarterTurns: turns, scale: context.scale))
        case .reshape(_, let key, let i, let points, let to):
            guard points.indices.contains(i), distance(o(points[i]), o(to)) >= 2 else { return }
            var out = points
            let anchor = i == 0 ? points.dropFirst().first : points[i - 1]
            out[i] = v(CommentGeometry.held(anchor.map { o($0) }, o(to), shift: shift))
            actions.reshape(key, points: out)
        case .place:
            break
        }
    }

    private func resizedFrame(_ a: CommentItem, _ h: Handle, from: ViewPoint, to: ViewPoint, shift: Bool) -> CGRect {
        let r = o(a.frame)
        let (f, t) = (o(from), o(to))
        let ratio: CGFloat? = shift && r.height > 0 ? r.width / r.height : nil
        return CommentGeometry.resized(r, h, by: CGSize(width: t.x - f.x, height: t.y - f.y), ratio: ratio)
    }

    private func click(_ p: Press, at raw: CGPoint, items: [CommentItem], allowed: Bool) {
        let at = v(raw)
        if case .place(let xfdf, _) = state.gesture {
            if allowed { actions.place(xfdf, page: page, at: at) }
            return
        }
        guard let tool else {
            // The Select tool.
            switch p.hit {
            case .body(let key), .handle(let key, _), .point(let key, _):
                if p.clickCount >= 2, allowed {
                    actions.editOnPage(key)
                } else if p.command || p.shift {
                    state.toggle(key)
                } else {
                    state.selectOnly(key)
                }
                state.reveal = true
            case .none:
                state.clearSelection()
            }
            return
        }
        guard allowed else { return }
        switch tool {
        case .ink, .freehandHighlight:
            state.clearSelection()
            actions.addDrawn(page: page, tool: tool, points: [at])
        case .polygon, .polyLine, .cloud:
            clickPoint(tool, at: raw, double: p.clickCount >= 2)
        case .note:
            state.clearSelection()
            state.composer = CommentComposer(page: page, at: at, kind: .note, text: "")
        case .textBox:
            state.clearSelection()
            state.composer = CommentComposer(page: page, at: at, kind: .textBox(to: nil), text: "")
        case .caret:
            state.clearSelection()
            state.composer = CommentComposer(page: page, at: at, kind: .caret, text: "")
        case .attach:
            state.clearSelection()
            actions.attach(page: page, at: at)
        default:
            break
        }
    }

    /// Polygon, connected lines and cloud: each click adds a corner; a click on the first point,
    /// a double-click, Enter or the menu's Complete finishes.
    private func clickPoint(_ tool: CommentTool, at raw: CGPoint, double: Bool) {
        let shift = NSEvent.modifierFlags.contains(.shift)
        guard case .draw(let pg, let t, var points) = state.gesture, pg == page, t == tool else {
            state.gesture = .draw(page: page, tool: tool, points: [v(raw)])
            state.clearSelection()
            return
        }
        if double {
            CommentKeys.finishDrawing(model)
            return
        }
        if closes(tool, points, raw) {
            state.gesture = nil
            actions.addDrawn(page: page, tool: tool, points: points)
            return
        }
        let next = CommentGeometry.held(points.last.map { o($0) }, raw, shift: shift)
        if let last = points.last, distance(o(last), next) < 2 { return }
        points.append(v(next))
        state.gesture = .draw(page: pg, tool: t, points: points)
    }

    private func closes(_ tool: CommentTool, _ points: [ViewPoint], _ p: CGPoint) -> Bool {
        points.count >= 3 && tool != .polyLine && distance(o(points[0]), p) <= 6
    }

    /// A raster of this page made since the last edit is on screen (the stale one is a placeholder).
    private var freshRaster: Bool {
        tab.renderer.images.keys.contains { $0.hasPrefix("\(page)@") }
    }

    // MARK: Hover tip

    /// Who wrote the comment under the pointer and what it says, beside the pointer (upstream
    /// `comments::describe`): the topmost of those with something to say.
    @ViewBuilder private func hoverTip(items: [CommentItem]) -> some View {
        if CommentHoverTip.shown(tool: tool, gesture: state.gesture, composing: state.composer != nil),
           let h = state.hover, h.page == page,
           let text = CommentHoverTip.top(items, at: h.at, hideEmptyHighlight: store.hideEmptyHighlightHover) {
            let p = o(h.at)
            let size = pageRect.size
            let flipX = p.x > size.width * 0.6
            let flipY = p.y > size.height * 0.8
            Text(text)
                .font(Typography.secondary)
                .lineLimit(8)
                .truncationMode(.tail)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                .frame(width: size.width, height: size.height, alignment: Alignment(horizontal: flipX ? .trailing : .leading, vertical: flipY ? .bottom : .top))
                .offset(x: flipX ? p.x - size.width - 8 : p.x + 14, y: flipY ? p.y - size.height - 8 : p.y + 20)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: Composer

    @ViewBuilder private var composerAnchor: some View {
        if let c = state.composer, c.page == page {
            let at = o(c.at)
            Color.clear
                .frame(width: 2, height: 2)
                .popover(isPresented: Binding(get: { state.composer?.page == page }, set: { if !$0 { state.composer = nil } }), arrowEdge: .trailing) {
                    CommentComposerCard(model: model, tab: tab)
                }
                .position(x: at.x, y: at.y)
                .allowsHitTesting(false)
        }
    }

    // MARK: Painting

    private func paint(_ gc: GraphicsContext, items: [CommentItem]) {
        let blue = Palette.marker
        // Hover outline (the Select tool).
        if tool == nil, state.gesture == nil, let h = state.hover, h.page == page {
            let p = o(h.at)
            if let a = items.filter({ a in a.parts.contains { o($0).insetBy(dx: -3, dy: -3).contains(p) } }).max(by: { $0.index < $1.index }),
               !state.isSelected(CommentKey(page: a.page, index: a.index)) {
                for r in a.parts { gc.stroke(Path(o(r).insetBy(dx: -2, dy: -2)), with: .color(blue.opacity(0.6)), lineWidth: 1) }
            }
        }
        // Flash after a click in the panel.
        if let f = state.flash, Int(f.page) == page, let a = items.first(where: { $0.index == f.index }) {
            for r in a.parts { gc.fill(Path(roundedRect: o(r).insetBy(dx: -3, dy: -3), cornerRadius: 3), with: .color(blue.opacity(0.22))) }
        }
        // Selection: the other selected comments get an outline; the one with the handles a frame.
        for key in state.selection where Int(key.page) == page {
            guard let a = items.first(where: { $0.index == key.index }) else { continue }
            var frame = o(a.frame)
            var parts = a.parts.map { o($0) }
            var points = a.points.map { o($0) }
            switch state.gesture {
            case .move(let pg, _, let from, let to) where pg == page && (key == state.selected || state.also.contains(key)) && !a.isMarkup:
                let d = CGSize(width: o(to).x - o(from).x, height: o(to).y - o(from).y)
                frame = frame.offsetBy(dx: d.width, dy: d.height)
                parts = parts.map { $0.offsetBy(dx: d.width, dy: d.height) }
                points = points.map { CGPoint(x: $0.x + d.width, y: $0.y + d.height) }
            case .resize(let pg, let k, let h, let from, let to) where pg == page && k == key:
                frame = resizedFrame(a, h, from: from, to: to, shift: NSEvent.modifierFlags.contains(.shift))
                parts = [frame]
            case .reshape(let pg, let k, let i, _, let to) where pg == page && k == key && points.indices.contains(i):
                points[i] = o(to)
            default:
                break
            }
            for r in parts { gc.stroke(Path(r.insetBy(dx: -2, dy: -2)), with: .color(blue), lineWidth: key == state.selected ? 1.5 : 1) }
            guard key == state.selected else { continue }
            if !points.isEmpty, a.reshapable {
                var line = Path()
                line.addLines(points)
                if a.subtype == "Polygon" { line.closeSubpath() }
                gc.stroke(line, with: .color(blue.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                for p in points { handle(gc, at: p) }
            } else if a.resizable {
                for h in Handle.all { handle(gc, at: CommentGeometry.handlePoint(frame, h)) }
            }
        }
        // Released drawings until the page's new raster shows them.
        let fresh = freshRaster
        for d in state.settling where d.paints(page: page, revision: tab.revision, fresh: fresh) {
            paintDrawing(gc, tool: d.tool, points: d.points.map { o($0) }, style: d.style)
        }
        paintGesture(gc)
    }

    private func handle(_ gc: GraphicsContext, at p: CGPoint) {
        let r = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
        gc.fill(Path(ellipseIn: r), with: .color(.white))
        gc.stroke(Path(ellipseIn: r), with: .color(Palette.marker), lineWidth: 1.5)
    }

    /// A drag drawing from its overlay points: the live preview, and a released one settling.
    private func paintDrawing(_ gc: GraphicsContext, tool t: CommentTool, points pts: [CGPoint], style: CommentStyle) {
        let color = style.color.swiftUI.opacity(style.opacity)
        let width = max(CGFloat(style.width) * context.scale, 1)
        switch t {
        case .ink, .freehandHighlight:
            guard let first = pts.first else { return }
            var path = Path()
            path.addLines(pts.count == 1 ? [first, first] : pts)
            gc.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        case .line, .arrow:
            guard pts.count == 2 else { return }
            var path = Path()
            path.move(to: pts[0]); path.addLine(to: pts[1])
            if t == .arrow {
                let d = CGPoint(x: pts[0].x - pts[1].x, y: pts[0].y - pts[1].y)
                let len = max(hypot(d.x, d.y), 0.001)
                let u = CGPoint(x: d.x / len, y: d.y / len)
                let s = (6 + 3 * CGFloat(style.width)) * context.scale
                for a in [0.52, -0.52] {
                    let r = CGPoint(x: u.x * cos(a) - u.y * sin(a), y: u.x * sin(a) + u.y * cos(a))
                    path.move(to: pts[1]); path.addLine(to: CGPoint(x: pts[1].x + r.x * s, y: pts[1].y + r.y * s))
                }
            }
            gc.stroke(path, with: .color(color), lineWidth: width)
        case .rectangle, .oval:
            guard pts.count == 2 else { return }
            let r = CGRect(x: min(pts[0].x, pts[1].x), y: min(pts[0].y, pts[1].y), width: abs(pts[0].x - pts[1].x), height: abs(pts[0].y - pts[1].y))
            let shape = t == .oval ? Path(ellipseIn: r) : Path(r)
            if let fill = style.fill { gc.fill(shape, with: .color(fill.swiftUI.opacity(style.fillOpacity ?? style.opacity))) }
            gc.stroke(shape, with: .color(color), lineWidth: width)
        default:
            break
        }
    }

    private func paintGesture(_ gc: GraphicsContext) {
        switch state.gesture {
        case .draw(let pg, let t, let points) where pg == page:
            let style = store.style(t)
            let color = style.color.swiftUI.opacity(style.opacity)
            let width = max(CGFloat(style.width) * context.scale, 1)
            let pts = points.map { o($0) }
            switch t {
            case .ink, .freehandHighlight, .line, .arrow, .rectangle, .oval:
                paintDrawing(gc, tool: t, points: pts, style: style)
            case .eraser:
                var path = Path()
                path.addLines(pts)
                let w = 2 * 3 * min(max(style.width, 0.5), 100)
                gc.stroke(path, with: .color(.gray.opacity(0.35)), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
            case .textBox:
                guard pts.count == 2 else { return }
                let r = CGRect(x: min(pts[0].x, pts[1].x), y: min(pts[0].y, pts[1].y), width: abs(pts[0].x - pts[1].x), height: abs(pts[0].y - pts[1].y))
                gc.stroke(Path(r), with: .color(Palette.marker), lineWidth: 1)
            case .callout:
                guard pts.count == 2 else { return }
                var path = Path()
                path.move(to: pts[0]); path.addLine(to: pts[1])
                gc.stroke(path, with: .color(color), lineWidth: width)
                gc.stroke(Path(CGRect(origin: pts[1], size: CGSize(width: 160 * context.scale, height: 40 * context.scale))), with: .color(color), lineWidth: width)
            case .polygon, .polyLine, .cloud:
                var line = pts
                if let h = state.hover, h.page == page {
                    let p = o(h.at)
                    line.append(closes(t, points, p) ? pts[0] : CommentGeometry.held(pts.last, p, shift: NSEvent.modifierFlags.contains(.shift)))
                }
                var path = Path()
                path.addLines(line)
                gc.stroke(path, with: .color(color), lineWidth: width)
                if t != .polyLine, pts.count >= 3, let first = pts.first {
                    gc.stroke(Path(ellipseIn: CGRect(x: first.x - 5, y: first.y - 5, width: 10, height: 10)), with: .color(Palette.marker), lineWidth: 1)
                }
            default:
                break
            }
        case .markText(let pg, let t, _, _) where pg == page:
            let tint = t == .highlight ? store.style(t).color.swiftUI.opacity(0.4) : Palette.marker.opacity(0.25)
            for r in markPreview { gc.fill(Path(o(r)), with: .color(tint)) }
        case .place(let xfdf, let count):
            guard let h = state.hover, h.page == page,
                  let b = try? model.engine.copiedCommentBounds(document: tab.id, page: UInt32(page), xfdf: xfdf) else { return }
            let size = o(ViewRect(x: 0, y: 0, width: b.width, height: b.height)).size
            let c = o(h.at)
            let r = CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height)
            gc.stroke(Path(r), with: .color(Palette.marker), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            let label = Text(String(localized: "Comments: \(count)")).font(Typography.secondary).foregroundStyle(Palette.marker)
            gc.draw(label, at: CGPoint(x: r.minX, y: r.minY - 4), anchor: .bottomLeading)
        default:
            break
        }
    }
}

/// DEBUG automation for screenshots: `--comments-panel` opens the Comments panel,
/// `--comment-tool <command>` picks a tool and `--comment-select` selects the first comment.
@MainActor
enum CommentDebugLaunch {
    private static var done = false
    static func apply(_ model: AppModel) {
        #if DEBUG
        guard !done, let actions = CommentActions(model) else { return }
        done = true
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--comments-panel"), model.rightPanel != .comments { model.toggleRightPanel(.comments) }
        if let i = args.firstIndex(of: "--comment-tool"), args.indices.contains(i + 1) { model.run(args[i + 1]) }
        if args.contains("--comment-select"), let first = actions.listing?.items.first(where: { $0.isComment }) {
            actions.state.selectOnly(CommentKey(page: first.page, index: first.index))
            actions.tab.go(to: Int(first.page))
        }
        // `--comment-hover`: the pointer rests on the first comment with a tip (its hover tip shows).
        // With `--page N`, a comment on that page (the app goes there itself).
        let shown = args.firstIndex(of: "--page").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil }.map { UInt32(max($0 - 1, 0)) } ?? 0
        if args.contains("--comment-hover"), let a = actions.listing?.items.filter({
            $0.page == shown && $0.isComment && $0.subtype != "Popup" && !$0.parts.isEmpty && CommentHoverTip.text($0, hideEmptyHighlight: false) != nil
        }).min(by: { $0.frame.y < $1.frame.y }) {
            let r = a.parts[0]
            actions.state.hover = (Int(a.page), ViewPoint(x: r.x + r.width / 2, y: r.y + r.height / 2))
        }
        if args.contains("--comment-dark") { model.theme = .dark }
        #endif
    }
}
