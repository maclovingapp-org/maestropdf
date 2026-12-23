import AppKit
import SwiftUI

/// The reading layer over each page (upstream `page_input` for the Select, Column select,
/// Marquee Zoom and Snapshot tools): search highlights, the text selection and its floating
/// actions, links, and the marquee rectangle.
struct ReadingLayer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let context: PageContext

    @State private var gesture: PointerGesture?
    @State private var marquee: CGRect?
    @State private var hovering = false

    private struct PointerGesture {
        var start: CGPoint
        var anchor: UInt32?
        var clicks: Int
        var column: Bool
        var moved = false
    }

    private var tab: DocumentTab { context.tab }
    private var page: Int { context.page }
    private var state: ReadingState { ReadingStore.state(for: tab) }
    private var mapper: PageMapper { PageMapper(tab: tab, page: page, scale: context.scale) }

    private enum Mode { case text, column, marquee, none }

    private var mode: Mode {
        switch model.quickTool {
        case .select: .text
        case .columnSelect: .column
        case .marqueeZoom, .snapshot: .marquee
        default: .none
        }
    }

    var body: some View {
        let size = CGSize(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)
        ZStack(alignment: .topLeading) {
            highlights
            // On a picture page with Select, Live Text (under this layer) takes the drag.
            if mode != .none, !(mode == .text && LiveTextOverlay.isActive(model: model, tab: tab, page: page)) {
                interaction(size: size)
            }
            if let marquee {
                Rectangle()
                    .strokeBorder(Palette.marquee, lineWidth: 1)
                    .background(Palette.marquee.opacity(0.08))
                    .frame(width: marquee.width, height: marquee.height)
                    .offset(x: marquee.minX, y: marquee.minY)
                    .allowsHitTesting(false)
            }
            if mode == .text || mode == .column { SelectionActions(context: context) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // Where the page is on screen, for the reader's place (New bookmark at the window's top).
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            ReadingStore.state(for: tab).pageFrames[page] = frame
        }
        .onDisappear { ReadingStore.state(for: tab).pageFrames[page] = nil }
    }

    // MARK: Highlights

    private var highlights: some View {
        let state = state
        let find = state.find
        let current = find?.current.flatMap { i in find?.matches.indices.contains(i) == true ? find?.matches[i] : nil }
        let hits = (find?.matches ?? []).filter { Int($0.page) == page }
        let selection = state.selection?.page == page ? state.selection : nil
        return Canvas { gc, _ in
            for hit in hits {
                let isCurrent = current.map { $0.page == hit.page && $0.start == hit.start } ?? false
                for r in hit.rects {
                    gc.fill(Path(mapper.toView(r)), with: .color(isCurrent ? Palette.currentSearchHit : Palette.otherSearchHit))
                }
            }
            if let selection {
                // One rounded box per line, drawn as one path so a long selection stays one fill.
                var lines = Path()
                for r in selection.rects {
                    let box = mapper.toView(NavViewRect(x0: Float(r.minX), y0: Float(r.minY), x1: Float(r.maxX), y1: Float(r.maxY)))
                    let radius = min(4, min(box.width, box.height) / 3)
                    lines.addRoundedRect(in: box, cornerSize: CGSize(width: radius, height: radius), style: .continuous)
                }
                gc.fill(lines, with: .color(Palette.textSelection))
                gc.stroke(lines, with: .color(Palette.glow.opacity(0.6)), lineWidth: 0.75)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Pointer

    private func interaction(size: CGSize) -> some View {
        // Comments on the page keep their own clicks: the layer leaves their boxes out.
        let comments = mode == .text ? ReadingActions.annotationRects(model, tab: tab, page: page).map { mapper.toView(NavViewRect(x0: Float($0.minX), y0: Float($0.minY), x1: Float($0.maxX), y1: Float($0.maxY))) } : []
        var shape = Path(CGRect(origin: .zero, size: size))
        for c in comments { shape = shape.subtracting(Path(c)) }
        return Color.clear
            .contentShape(shape)
            .onContinuousHover { phase in hover(phase) }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in changed(value) }
                    .onEnded { value in ended(value) }
            )
            .accessibilityHidden(true)
    }

    private func hover(_ phase: HoverPhase) {
        switch phase {
        case let .active(location):
            state.pointer = (page, mapper.toPage(location))
            let cursor: NSCursor
            switch mode {
            case .marquee, .column: cursor = .crosshair
            case .text:
                if link(at: location) != nil {
                    cursor = .pointingHand
                } else if overText(location) {
                    cursor = NSEvent.modifierFlags.contains(.option) ? .crosshair : .iBeam
                } else {
                    cursor = .arrow
                }
            case .none: cursor = .arrow
            }
            cursor.set()
            hovering = true
        case .ended:
            if hovering { NSCursor.arrow.set() }
            hovering = false
        }
    }

    private func overText(_ location: CGPoint) -> Bool {
        guard let layout = ReadingActions.layout(model, tab: tab, page: page) else { return false }
        let p = mapper.toPage(location)
        return layout.lines.contains { r in
            CGRect(x: CGFloat(r.x0), y: CGFloat(r.y0), width: CGFloat(r.x1 - r.x0), height: CGFloat(r.y1 - r.y0)).insetBy(dx: -1, dy: -1).contains(p)
        }
    }

    private func link(at location: CGPoint) -> PageLink? {
        guard mode == .text else { return nil }
        return ReadingActions.links(model, tab: tab, page: page).first { mapper.toView($0.rect).contains(location) }
    }

    private func changed(_ value: DragGesture.Value) {
        if gesture == nil { begin(at: value.startLocation) }
        guard var g = gesture else { return }
        if hypot(value.location.x - g.start.x, value.location.y - g.start.y) > 3 { g.moved = true }
        gesture = g
        let clamped = CGPoint(x: min(max(value.location.x, 0), context.pointSize.width * context.scale), y: min(max(value.location.y, 0), context.pointSize.height * context.scale))
        switch mode {
        case .marquee:
            if g.moved { marquee = CGRect(x: min(g.start.x, clamped.x), y: min(g.start.y, clamped.y), width: abs(clamped.x - g.start.x), height: abs(clamped.y - g.start.y)) }
        case .text, .column:
            guard g.moved, g.clicks < 2 else { return }
            if g.column {
                let rect = mapper.toPage(rect: CGRect(x: min(g.start.x, clamped.x), y: min(g.start.y, clamped.y), width: abs(clamped.x - g.start.x), height: abs(clamped.y - g.start.y)))
                let r = CGRect(x: CGFloat(rect.x0), y: CGFloat(rect.y0), width: CGFloat(rect.x1 - rect.x0), height: CGFloat(rect.y1 - rect.y0))
                select(TextSelection(page: page, span: .column(r)))
            } else if let anchor = g.anchor {
                let p = mapper.toPage(clamped)
                if let head = try? model.engine.textGlyphAt(document: tab.id, page: UInt32(page), x: Float(p.x), y: Float(p.y), nearest: true) {
                    select(TextSelection(page: page, span: .run(anchor: anchor, head: head)))
                }
            }
        case .none:
            break
        }
    }

    private func begin(at location: CGPoint) {
        let clicks = max(NSApp.currentEvent?.clickCount ?? 1, 1)
        let flags = NSEvent.modifierFlags
        let column = mode == .column || flags.contains(.option)
        var g = PointerGesture(start: location, anchor: nil, clicks: clicks, column: column)
        // A click on a page takes ⌘A back from the Pages panel.
        state.pagesFocused = false
        guard mode == .text || mode == .column else {
            gesture = g
            return
        }
        let p = mapper.toPage(location)
        let state = state
        let nearest = try? model.engine.textGlyphAt(document: tab.id, page: UInt32(page), x: Float(p.x), y: Float(p.y), nearest: true)
        // Shift-click extends the selection on its page.
        if flags.contains(.shift), let s = state.selection, s.page == page, case let .run(anchor, _) = s.span, let nearest {
            g.anchor = anchor
            select(TextSelection(page: page, span: .run(anchor: anchor, head: nearest)))
        } else if clicks >= 2, mode == .text, let nearest,
                  let unit = try? model.engine.textClickUnit(document: tab.id, page: UInt32(page), glyph: nearest, clicks: UInt32(min(clicks, 4))) {
            select(TextSelection(page: page, span: .run(anchor: unit.start, head: unit.end)))
        } else {
            g.anchor = nearest
            if link(at: location) == nil { state.clearSelection() }
        }
        gesture = g
    }

    private func ended(_ value: DragGesture.Value) {
        defer {
            gesture = nil
            marquee = nil
        }
        guard let g = gesture else { return }
        switch mode {
        case .marquee:
            let rect = g.moved ? (marquee ?? .zero) : CGRect(origin: g.start, size: .zero)
            let r = mapper.toPage(rect: rect)
            ReadingActions.finishMarquee(
                page: page,
                rect: CGRect(x: CGFloat(r.x0), y: CGFloat(r.y0), width: CGFloat(r.x1 - r.x0), height: CGFloat(r.y1 - r.y0)),
                model: model, tab: tab, displayScale: displayScale)
        case .text:
            // A click that is released over a link follows it.
            if !g.moved, g.clicks == 1, let link = link(at: value.location) {
                ReadingActions.follow(link, model: model, tab: tab)
            }
            tab.go(to: page, recordHistory: false)
        case .column, .none:
            break
        }
    }

    private func select(_ selection: TextSelection) {
        let state = state
        state.allText = false
        state.actionsDismissed = nil
        state.selection = ReadingActions.resolve(selection, in: model, tab: tab)
    }
}

/// The actions next to a text selection (upstream `selection_actions`): Add comment, Highlight,
/// Underline, Strikethrough, Replace text, Copy.
struct SelectionActions: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    var body: some View {
        let tab = context.tab
        let state = ReadingStore.state(for: tab)
        if let s = state.selection, s.page == context.page, !s.text.isEmpty, state.actionsDismissed != s, let last = s.rects.last {
            let mapper = PageMapper(tab: tab, page: context.page, scale: context.scale)
            let anchor = mapper.toView(NavViewRect(x0: Float(last.minX), y0: Float(last.minY), x1: Float(last.maxX), y1: Float(last.maxY)))
            let pageHeight = context.pointSize.height * context.scale
            let pageWidth = context.pointSize.width * context.scale
            let below = anchor.maxY + 48 < pageHeight
            let y = below ? anchor.maxY + 6 : max(anchor.minY - 44, 6)
            let canComment = model.isEnabled("comment.highlight")
            let canCopy = model.isEnabled("edit.copy")
            HStack(spacing: 2) {
                button("Add comment", enabled: canComment) { ReadingActions.compose(replace: false, model: model, tab: tab) }
                button("Highlight", enabled: canComment) { ReadingActions.markup("highlight", model: model, tab: tab) }
                button("Underline", enabled: canComment) { ReadingActions.markup("underline", model: model, tab: tab) }
                button("Strikethrough", enabled: canComment) { ReadingActions.markup("strikeout", model: model, tab: tab) }
                button("Replace text", enabled: canComment) { ReadingActions.compose(replace: true, model: model, tab: tab) }
                button("Copy", enabled: canCopy) {
                    ReadingActions.copy(model)
                    state.actionsDismissed = s
                }
            }
            .padding(4)
            .floating(in: Capsule())
            .fixedSize()
            .alignmentGuide(.leading) { _ in -min(max(anchor.minX, 8), max(pageWidth - 470, 8)) }
            .alignmentGuide(.top) { _ in -y }
        }
    }

    private func button(_ title: LocalizedStringKey, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(Typography.body).lineLimit(1) }
            .buttonStyle(BarButtonStyle())
            .disabled(!enabled)
    }
}
