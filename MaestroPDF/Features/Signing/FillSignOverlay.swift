import AppKit
import SwiftUI

/// What Fill & Sign and the signing tools do on a page (upstream `fill_sign::page_input`,
/// `fill_sign::type_box` and `sign_ui::page_input`).
struct FillSignOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var state = SigningState.shared
    @State private var press: FillPress?
    /// The pointer is over a mark (or its handle): the press would be the mark's.
    @State private var overMark = false

    var body: some View {
        let isActiveTab = model.activeTabID == context.tab.id
        let tool = model.quickTool
        ZStack(alignment: .topLeading) {
            if isActiveTab, let fill = tool.fillTool {
                fillLayer(fill)
            } else if isActiveTab, case .signArea = tool {
                signAreaLayer
            }
            if let box = state.typeBox, box.tab == context.tab.id, box.page == context.page {
                let o = context.overlayPoint(box.origin)
                FillTypeBoxEditor(context: context)
                    .offset(x: o.x, y: o.y)
            }
        }
        .frame(width: context.overlaySize.width, height: context.overlaySize.height, alignment: .topLeading)
    }

    // MARK: Fill tools

    /// The comments on this page a press can land on (upstream `!over_mark`: a mark already placed
    /// takes its own press, so it can be selected, moved and resized with a fill tool active).
    private var marks: (items: [CommentItem], allowed: Bool) {
        let listing = CommentsStore.shared.listing(context.tab, engine: model.engine)
        let items = (listing?.hidden ?? true) ? [] : (listing?.items ?? []).filter { Int($0.page) == context.page && $0.isComment && $0.subtype != "Popup" }
        return (items, listing?.allowed ?? false)
    }

    private func fillLayer(_ fill: FillTool) -> some View {
        let (items, allowed) = marks
        let comments = CommentsStore.shared.state(context.tab)
        // Read here so the layer follows the selection and a move in progress.
        let _ = (comments.selected, comments.gesture)
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
            // Each mark takes a right-click for its own menu (the comment menu, as with Select).
            ForEach(Array(markRects(items).enumerated()), id: \.offset) { _, r in
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .contextMenu { CommentContextMenu(model: model, tab: context.tab, page: context.page, items: items) }
            }
            if !overMark, let ghost = ghostRect(fill), case .image(let png, _, _) = state.saved(initials: fill == .initials) {
                // Upright on the page, so it turns with the view.
                let quarter = context.rotation % 2 != 0
                SignatureImageView(png: png)
                    .frame(width: quarter ? ghost.height : ghost.width, height: quarter ? ghost.width : ghost.height)
                    .rotationEffect(.degrees(Double(context.rotation) * 90))
                    .frame(width: ghost.width, height: ghost.height)
                    .offset(x: ghost.minX, y: ghost.minY)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: context.overlaySize.width, height: context.overlaySize.height, alignment: .topLeading)
        .onContinuousHover { phase in
            switch phase {
            case .active(let p):
                state.hover = (context.tab.id, context.page, p)
                comments.hover = (context.page, commentPoint(p))
                let over = markHit(p, items: items, allowed: allowed) != .none
                if over != overMark { overMark = over }
            case .ended:
                if state.hover?.page == context.page { state.hover = nil }
                if comments.hover?.page == context.page { comments.hover = nil }
                overMark = false
            }
        }
        .pointerStyle(press?.dragging == true && press?.hit != FillMarkHit.none ? .grabActive : overMark ? .default : fill == .text ? .horizontalText : .rectSelection)
        .gesture(markGesture(fill, items: items, allowed: allowed))
    }

    // MARK: Marks under a fill tool

    /// The comment layer's geometry: the page's view space before View ▸ Rotate View.
    private var baseSize: CGSize {
        let pages = context.tab.summary.pages
        guard pages.indices.contains(context.page) else { return context.pointSize }
        return CGSize(width: CGFloat(pages[context.page].width), height: CGFloat(pages[context.page].height))
    }

    private func overlay(_ r: ViewRect) -> CGRect {
        CommentGeometry.toOverlay(r, size: baseSize, quarterTurns: context.tab.viewRotation, scale: context.scale)
    }

    private func overlay(_ p: ViewPoint) -> CGPoint {
        CommentGeometry.toOverlay(p, size: baseSize, quarterTurns: context.tab.viewRotation, scale: context.scale)
    }

    private func commentPoint(_ p: CGPoint) -> ViewPoint {
        CommentGeometry.toView(p, size: baseSize, quarterTurns: context.tab.viewRotation, scale: context.scale)
    }

    private func markRects(_ items: [CommentItem]) -> [CGRect] {
        items.flatMap { a in a.parts.map { overlay($0).insetBy(dx: -3, dy: -3) } }
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// What a press at `p` lands on: the selected mark's resize handle, then the topmost mark.
    private func markHit(_ p: CGPoint, items: [CommentItem], allowed: Bool) -> FillMarkHit {
        let comments = CommentsStore.shared.state(context.tab)
        if allowed, comments.gesture == nil, let sel = comments.selected, Int(sel.page) == context.page,
           let a = items.first(where: { $0.index == sel.index }), a.resizable,
           let h = Handle.all.first(where: { distance(CommentGeometry.handlePoint(overlay(a.frame), $0), p) <= 7 }) {
            return .handle(sel, h)
        }
        let top = items.filter { a in a.parts.contains { overlay($0).insetBy(dx: -3, dy: -3).contains(p) } }.max { $0.index < $1.index }
        return top.map { .body(CommentKey(page: $0.page, index: $0.index)) } ?? .none
    }

    /// One gesture for the page: a click nobody holds is the fill tool's; a press on a mark
    /// selects it, and a drag moves it or (by a handle) resizes it, as the Select tool does.
    private func markGesture(_ fill: FillTool, items: [CommentItem], allowed: Bool) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if press == nil {
                    let flags = NSEvent.modifierFlags
                    press = FillPress(start: value.startLocation, hit: markHit(value.startLocation, items: items, allowed: allowed),
                                      clickCount: NSApp.currentEvent?.clickCount ?? 1, command: flags.contains(.command), shift: flags.contains(.shift))
                }
                guard var p = press else { return }
                if !p.dragging, distance(value.location, p.start) >= 3 {
                    p.dragging = true
                    press = p
                    beginMarkDrag(p, items: items, allowed: allowed)
                }
                if p.dragging { continueMarkDrag(to: value.location) }
            }
            .onEnded { value in
                guard let p = press else { return }
                press = nil
                switch (p.hit, p.dragging) {
                case (.none, false):
                    click(fill, at: value.location)
                case (.none, true):
                    break // A drag on the page places nothing.
                case (_, true):
                    endMarkDrag(items: items)
                case (.body(let key), false), (.handle(let key, _), false):
                    FillTypeBoxEditor.commit(model: model)
                    let comments = CommentsStore.shared.state(context.tab)
                    if p.clickCount >= 2, allowed {
                        CommentActions(model: model, tab: context.tab).editOnPage(key)
                    } else if p.command || p.shift {
                        comments.toggle(key)
                    } else {
                        comments.selectOnly(key)
                    }
                    comments.reveal = true
                }
            }
    }

    private func beginMarkDrag(_ p: FillPress, items: [CommentItem], allowed: Bool) {
        let comments = CommentsStore.shared.state(context.tab)
        let start = commentPoint(p.start)
        switch p.hit {
        case .handle(let key, let h) where allowed:
            comments.gesture = .resize(page: context.page, key: key, handle: h, from: start, to: start)
        case .body(let key):
            FillTypeBoxEditor.commit(model: model)
            guard let a = items.first(where: { $0.index == key.index }), !a.isMarkup else { return }
            if !comments.isSelected(key) {
                comments.selectOnly(key)
            } else {
                if let previous = comments.selected, previous != key { comments.also.append(previous) }
                comments.selected = key
                comments.also.removeAll { $0 == key }
            }
            comments.reveal = true
            if allowed { comments.gesture = .move(page: context.page, key: key, from: start, to: start) }
        default:
            break
        }
    }

    private func continueMarkDrag(to raw: CGPoint) {
        let comments = CommentsStore.shared.state(context.tab)
        switch comments.gesture {
        case .move(let pg, let key, let from, _) where pg == context.page:
            comments.gesture = .move(page: pg, key: key, from: from, to: commentPoint(raw))
        case .resize(let pg, let key, let h, let from, _) where pg == context.page:
            comments.gesture = .resize(page: pg, key: key, handle: h, from: from, to: commentPoint(raw))
        default:
            break
        }
    }

    private func endMarkDrag(items: [CommentItem]) {
        let comments = CommentsStore.shared.state(context.tab)
        guard let gesture = comments.gesture, gesture.page == context.page else { return }
        comments.gesture = nil
        let actions = CommentActions(model: model, tab: context.tab)
        switch gesture {
        case .move(_, let key, let from, let to):
            guard distance(overlay(from), overlay(to)) >= 2 else { return }
            let others = comments.also.filter { Int($0.page) == context.page && $0 != key }
            actions.move([key] + others, dx: to.x - from.x, dy: to.y - from.y)
        case .resize(_, let key, let h, let from, let to):
            guard let a = items.first(where: { $0.index == key.index }) else { return }
            let r = overlay(a.frame)
            let (f, t) = (overlay(from), overlay(to))
            let ratio: CGFloat? = NSEvent.modifierFlags.contains(.shift) && r.height > 0 ? r.width / r.height : nil
            let sized = CommentGeometry.resized(r, h, by: CGSize(width: t.x - f.x, height: t.y - f.y), ratio: ratio)
            guard sized.width >= 4, sized.height >= 4 else { return }
            actions.resize(key, to: CommentGeometry.toView(sized, size: baseSize, quarterTurns: context.tab.viewRotation, scale: context.scale))
        default:
            break
        }
    }

    /// An image signature shows under the pointer before it is placed.
    private func ghostRect(_ fill: FillTool) -> CGRect? {
        guard fill == .signature || fill == .initials, let hover = state.hover, hover.tab == context.tab.id, hover.page == context.page,
              case .image(_, let w, let h) = state.saved(initials: fill == .initials) else { return nil }
        let p = viewPoint(hover.point)
        guard let r = try? model.engine.fillImageSignatureRect(document: context.tab.id, page: UInt32(context.page), x: p.x, y: p.y, width: UInt32(w), height: UInt32(h), initials: fill == .initials), r.count == 4 else { return nil }
        return context.overlayRect(x0: r[0], y0: r[1], x1: r[2], y1: r[3])
    }

    /// A point in the page view (zoomed, turned by the view rotation) as page view-space points.
    private func viewPoint(_ p: CGPoint) -> CGPoint { context.viewSpacePoint(p) }

    private func click(_ fill: FillTool, at location: CGPoint) {
        let tab = context.tab
        let page = UInt32(context.page)
        let p = viewPoint(location)
        let author = state.author
        // Clicking away from an open box commits it first.
        FillTypeBoxEditor.commit(model: model)
        switch fill {
        case .text:
            // A new box deselects, as a comment tool's note or text box does.
            CommentsStore.shared.state(tab).clearSelection()
            let look = state.look
            let origin = (try? model.engine.fillTextOrigin(document: tab.id, page: page, x: p.x, y: p.y, size: look.size)).flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil } ?? p
            state.typeBox = FillTypeBox(tab: tab.id, page: context.page, click: p, origin: origin, look: look)
        case .date:
            do {
                let summary = try model.engine.fillAddDate(document: tab.id, page: page, x: p.x, y: p.y, look: state.look, author: author)
                tab.update(summary)
                model.refreshCommands()
            } catch {
                model.toast(error.localizedDescription)
            }
        case .signature, .initials:
            let initials = fill == .initials
            guard let saved = state.saved(initials: initials) else {
                SigningCommands.openPad(initials: initials, model: model)
                return
            }
            let before = tab.revision
            model.applyEdit(tab) {
                try model.engine.fillPlaceSignature(document: tab.id, page: page, x: p.x, y: p.y, initials: initials, strokes: saved.flatStrokes, text: saved.text, image: saved.png, author: author)
            }
            guard tab.revision != before else { return }
            Suggestions.shared.signed.insert(tab.id)
            // Placed once; then the new signature is selected, to adjust it with Select.
            SigningCommands.selectNewest(on: context.page, in: tab, model: model)
            state.hover = nil
            model.quickTool = .select
        case .check, .cross, .dot, .line:
            model.applyEdit(tab) {
                try model.engine.fillAddMark(document: tab.id, page: page, x: p.x, y: p.y, mark: fill.rawValue, author: author)
            }
        }
    }

    // MARK: Signature rectangle (Digitally sign, Certify)

    private var signAreaLayer: some View {
        let drag = state.signDrag.flatMap { $0.tab == context.tab.id && $0.page == context.page ? $0 : nil }
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            let size = context.overlaySize
                            let end = CGPoint(x: min(max(value.location.x, 0), size.width), y: min(max(value.location.y, 0), size.height))
                            state.signDrag = (context.tab.id, context.page, value.startLocation, end)
                        }
                        .onEnded { _ in finishDrag() }
                )
            if let drag {
                let r = CGRect(x: min(drag.start.x, drag.end.x), y: min(drag.start.y, drag.end.y), width: abs(drag.end.x - drag.start.x), height: abs(drag.end.y - drag.start.y))
                Rectangle()
                    .fill(Palette.marker.opacity(0.11))
                    .overlay(Rectangle().strokeBorder(Palette.marker, lineWidth: 1))
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
                    .allowsHitTesting(false)
            }
        }
    }

    private func finishDrag() {
        guard let drag = state.signDrag, drag.tab == context.tab.id else { return }
        state.signDrag = nil
        let r = CGRect(x: min(drag.start.x, drag.end.x), y: min(drag.start.y, drag.end.y), width: abs(drag.end.x - drag.start.x), height: abs(drag.end.y - drag.start.y))
        guard r.width >= 8, r.height >= 8, case .signArea(let certify) = model.quickTool else { return }
        SigningCommands.startSigning(model: model, page: context.page, rect: context.viewSpaceRect(r), field: nil, certify: certify ? 2 : nil)
    }
}

/// The in-place editor for typed Fill & Sign text: white in every theme, in the text's colour
/// and size, with the border it will get. Escape cancels; losing focus or Return commits.
struct FillTypeBoxEditor: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var state = SigningState.shared
    @FocusState private var focused: Bool

    var body: some View {
        if let box = state.typeBox {
            let zoom = context.scale
            let size = max(CGFloat(box.look.size) * zoom, 8)
            let color = Color(.sRGB, red: box.look.red, green: box.look.green, blue: box.look.blue)
            let width = min(max(textWidth(box.text, size: size) + 9, 8 * CGFloat(box.look.size) * 0.6 * zoom, 60), 600)
            TextField(String(localized: "Type text"), text: Binding(get: { state.typeBox?.text ?? "" }, set: { state.typeBox?.text = $0 }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: size))
                .foregroundStyle(color)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .frame(width: width, alignment: .leading)
                .background(Color.white.opacity(0.9))
                .overlay { border(box.look, zoom: zoom) }
                .environment(\.colorScheme, .light)
                .focused($focused)
                .accessibilityLabel(Text("Text to place"))
                .onAppear { focused = true }
                .onKeyPress(.escape) {
                    state.typeBox = nil
                    return .handled
                }
                .onSubmit { Self.commit(model: model) }
                .onChange(of: focused) { _, now in if !now { Self.commit(model: model) } }
        }
    }

    @ViewBuilder
    private func border(_ look: FillTextLook, zoom: CGFloat) -> some View {
        if look.borderWidth > 0 {
            let w = max(CGFloat(look.borderWidth) * zoom, 1)
            let c = look.borderColor.flatMap { $0.count == 3 ? Color(.sRGB, red: $0[0], green: $0[1], blue: $0[2]) : nil } ?? Color(.sRGB, red: look.red, green: look.green, blue: look.blue)
            switch look.borderShape {
            case "oval": Ellipse().stroke(c, lineWidth: w).padding(-w)
            case "circle": Circle().stroke(c, lineWidth: w).padding(-w)
            default: Rectangle().stroke(c, lineWidth: w).padding(-w / 2)
            }
        }
    }

    private func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    }

    /// Commit the open box (if it has text) as a typewriter annotation.
    static func commit(model: AppModel) {
        let state = SigningState.shared
        guard let box = state.typeBox else { return }
        state.typeBox = nil
        guard !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let tab = model.tab(box.tab) else { return }
        model.applyEdit(tab) {
            try model.engine.fillAddText(document: tab.id, page: UInt32(box.page), x: box.click.x, y: box.click.y, text: box.text, look: box.look, author: state.author)
        }
    }
}

/// What a press under a fill tool lands on.
enum FillMarkHit: Equatable {
    case none
    case body(CommentKey)
    case handle(CommentKey, Handle)
}

/// A press under a fill tool, from its start.
struct FillPress {
    var start: CGPoint
    var hit: FillMarkHit
    var clickCount: Int
    var command: Bool
    var shift: Bool
    var dragging = false
}
