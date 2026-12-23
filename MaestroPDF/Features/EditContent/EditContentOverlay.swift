import AppKit
import SwiftUI

/// What a press on the page landed on (the upstream app's page router owners for Edit a PDF).
enum EditPress: Equatable {
    case empty
    case added(UInt32)
    case addedCorner(UInt32, left: Bool, top: Bool)
    case paragraph(UInt32)
    case paragraphEdge(UInt32, left: Bool)
    case image(UInt32)
    case imageCorner(UInt32, left: Bool, top: Bool)
    /// The selected image's rotate knob.
    case imageKnob(UInt32)
    case objects
    case link(UInt32)
    /// Crop mode: a grip (0–7, clockwise from the top-left) or the box itself (8).
    case crop(grip: Int)
    /// Crop mode: outside the box kept.
    case cropOutside
}

/// While an added item is moved, or a picture resized by a corner: the page without it and the
/// item alone, so the item's own pixels follow the pointer (upstream `MoveBackground`).
private struct MovePreview {
    let key: EditPageKey
    let index: UInt32
    let revision: Int
    var background: CGImage?
    var item: CGImage?
    /// The applied box (page space) while the page raster catches up.
    var settling: CGRect?
    var ready: Bool { background != nil && item != nil }
}

/// The Edit text & images, Add text and Link tools on one page: outlines, handles, the inline
/// editors and every gesture (upstream `content_ui`, `edit_text_ui`, `object_ui`, `link_ui`).
/// With the Edit panel open, the Select tool picks up added content too.
///
/// Everything is worked out in page space (the unturned page at the zoom); the view rotation
/// turns it onto the screen, and pointer positions are turned back (upstream `PageXform`).
struct EditContentOverlay: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let context: PageContext
    private var state: EditContentState { EditContentState.shared }

    /// Page space.
    @State private var press: (at: CGPoint, target: EditPress, shift: Bool)?
    @State private var now: CGPoint?
    @State private var hover: CGPoint?
    @State private var lastClick: (time: Date, target: EditPress)?
    @State private var preview: MovePreview?

    private var tab: DocumentTab { context.tab }
    private var key: EditPageKey { EditPageKey(document: tab.id, page: context.page) }
    private var scale: CGFloat { context.scale }
    private var tool: QuickTool { model.quickTool }
    /// The Select tool with the Edit panel open: only added content takes the pointer.
    private var selectPicksContent: Bool { tool == .select && EditContent.panelOpen(model) }
    private var active: Bool { tool == .addText || tool == .editText || tool == .link || selectPicksContent }

    private var turns: Int { EditGeometry.turns(tab.viewRotation) }
    /// The page view's size before the view rotation.
    private var pageSize: CGSize {
        let base = context.unrotatedSize == .zero ? context.pointSize : context.unrotatedSize
        return CGSize(width: base.width * scale, height: base.height * scale)
    }
    private var viewSize: CGSize { CGSize(width: context.pointSize.width * scale, height: context.pointSize.height * scale) }
    private var toView: CGAffineTransform { EditGeometry.transform(turns: turns, size: pageSize) }
    private func toPage(_ p: CGPoint) -> CGPoint { EditGeometry.toPage(p, turns: turns, size: pageSize) }

    /// Selection and edit outlines on the page.
    static var outline: Color { Palette.marker }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if active {
                ZStack(alignment: .topLeading) {
                    Canvas { gc, _ in
                        gc.concatenate(toView)
                        draw(&gc)
                    }
                    .allowsHitTesting(false)
                    Color.clear
                        .contentShape(selectPicksContent ? AnyShape(HitArea(rects: selectHitRects)) : AnyShape(Rectangle()))
                        .gesture(dragGesture)
                        .onContinuousHover { phase in
                            if case .active(let p) = phase {
                                let u = toPage(p)
                                hover = u
                                updateCursor(u)
                            } else {
                                hover = nil
                                NSCursor.arrow.set()
                            }
                        }
                        .contextMenu { contextMenu }
                    editors
                    cropBar
                }
                .frame(width: viewSize.width, height: viewSize.height, alignment: .topLeading)
                .onAppear { state.installKeyMonitor(model) }
            }
        }
        .onChange(of: model.quickTool) { old, new in
            guard context.page == tab.currentPage || state.draft?.key == key || state.paragraph?.key == key else { return }
            if old != new {
                state.applyParagraph(model)
                state.finishDraft(model)
                if new != .editText && new != .addText { state.clearSelection() }
            }
        }
        .onChange(of: tab.revision) { _, _ in
            // The page raster has the applied move once it is redrawn; keep the preview a moment.
            guard preview?.settling != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if preview?.settling != nil { preview = nil } }
        }
    }

    // MARK: Inventories

    private var added: [AddedItem] { state.addedItems(tab, engine: model.engine, page: context.page) }
    private var blocks: [TextBlockInfo] { state.textBlocks(tab, engine: model.engine, page: context.page) }
    private var images: [PageImageInfo] { state.pageImages(tab, engine: model.engine, page: context.page) }
    private var links: [EditLinkInfo] { state.links(tab, engine: model.engine, page: context.page) }

    /// A view-space rectangle in page space.
    private func view(_ r: EditRect) -> CGRect { r.scaled(scale) }
    private func view(_ r: CGRect) -> CGRect { CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale) }

    /// What the pointer can take with the Select tool: the added items and the selected one's grips.
    private var selectHitRects: [CGRect] {
        var rects = added.map { view($0.rect).insetBy(dx: -2, dy: -2) }
        if let s = state.selectedAdded, s.key == key, let item = added.first(where: { $0.index == s.index }) {
            rects += corners(view(item.rect)).map { CGRect(x: $0.x - 6, y: $0.y - 6, width: 12, height: 12) }
        }
        return rects.map { $0.applying(toView) }
    }

    // MARK: Drawing

    private func draw(_ gc: inout GraphicsContext) {
        let blue = Self.outline
        let delta = dragDelta
        if let p = state.paragraph, p.key == key, let bg = state.paragraphBackground {
            gc.draw(Image(decorative: bg, scale: 1), in: CGRect(origin: .zero, size: pageSize))
        }
        drawMovePreview(&gc, delta: delta)
        switch tool {
        case .link:
            for l in links {
                let selected = state.selectedLink.map { $0.key == key && $0.index == l.index } ?? false
                gc.stroke(Path(view(l.rect)), with: .color(blue), lineWidth: selected ? 2 : 1)
            }
            if case .empty = press?.target, let r = marquee { gc.stroke(Path(r), with: .color(blue), style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
        case .editText:
            let hovered = hover.flatMap(paragraphAt)
            for b in blocks where !(state.paragraph?.key == key && state.paragraph?.block.index == b.index) {
                let r = view(b.rect)
                let isHover = hovered == b.index
                gc.stroke(Path(r), with: .color(blue.opacity(isHover ? 1 : 0.35)), lineWidth: isHover ? 1.5 : 0.75)
                if isHover, upright(b) {
                    for x in [r.minX, r.maxX] {
                        let h = min(max(r.height * 0.5, 14), 28)
                        gc.fill(Path(roundedRect: CGRect(x: x - 3.5, y: r.midY - h / 2, width: 7, height: h), cornerRadius: 3), with: .color(blue))
                    }
                }
                if case .paragraph(let i) = press?.target, i == b.index, let d = delta {
                    gc.stroke(Path(r.offsetBy(dx: d.width, dy: d.height)), with: .color(blue), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                if case .paragraphEdge(let i, let left) = press?.target, i == b.index, let d = delta {
                    let moved = left ? CGRect(x: r.minX + d.width, y: r.minY, width: max(8, r.width - d.width), height: r.height) : CGRect(x: r.minX, y: r.minY, width: max(8, r.width + d.width), height: r.height)
                    gc.stroke(Path(moved), with: .color(blue), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            for img in images {
                let r = view(img.rect)
                let selected = state.selectedImage.map { $0.key == key && $0.index == img.index } ?? false
                if state.crop?.key == key, state.crop?.index == img.index { continue }
                if selected {
                    if case .imageKnob(let i) = press?.target, i == img.index {
                        drawTurning(&gc, r)
                        continue
                    }
                    gc.stroke(Path(r), with: .color(blue), lineWidth: 1.5)
                    for c in corners(r) { handle(&gc, c) }
                    let (knob, stem) = EditGeometry.rotateKnob(r)
                    var line = Path(); line.move(to: stem); line.addLine(to: knob)
                    gc.stroke(line, with: .color(blue), lineWidth: 1)
                    gc.fill(Path(ellipseIn: CGRect(x: knob.x - 5, y: knob.y - 5, width: 10, height: 10)), with: .color(blue))
                    if let d = delta, pressIsImage(img.index) {
                        gc.stroke(Path(draggedImageRect(r, d)), with: .color(blue), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }
                } else if hover.map({ r.contains($0) }) ?? false, hover.flatMap(paragraphAt) == nil {
                    gc.stroke(Path(r), with: .color(blue.opacity(0.6)), lineWidth: 1)
                }
            }
            drawObjects(&gc, delta: delta)
            if case .empty = press?.target, let r = marquee {
                gc.fill(Path(r), with: .color(blue.opacity(0.08)))
                gc.stroke(Path(r), with: .color(blue), lineWidth: 1)
            }
            drawCrop(&gc)
        default:
            break
        }
        if tool == .addText || tool == .editText || selectPicksContent { drawAdded(&gc, delta: delta) }
    }

    /// The selected picture turning with the knob: its outline turned, and the angle.
    private func drawTurning(_ gc: inout GraphicsContext, _ r: CGRect) {
        let blue = Self.outline
        let degrees = turningDegrees(r)
        var outline = Path()
        outline.addLines(EditGeometry.turnedCorners(r, degrees: degrees))
        outline.closeSubpath()
        gc.stroke(outline, with: .color(blue), lineWidth: 1.5)
        let knob = EditGeometry.turn(EditGeometry.rotateKnob(r).knob, around: CGPoint(x: r.midX, y: r.midY), degrees: degrees)
        let label = Text("\(Int(degrees.rounded()))°").font(Typography.secondary).monospacedDigit().foregroundStyle(blue)
        let resolved = gc.resolve(label)
        let size = resolved.measure(in: CGSize(width: 200, height: 40))
        let box = CGRect(x: knob.x - size.width / 2 - 4, y: knob.y - 14 - size.height / 2 - 2, width: size.width + 8, height: size.height + 4)
        gc.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(.white))
        gc.stroke(Path(roundedRect: box, cornerRadius: 3), with: .color(blue), lineWidth: 1)
        gc.draw(resolved, at: CGPoint(x: box.midX, y: box.midY))
    }

    private func turningDegrees(_ r: CGRect) -> Double {
        guard let press, let now else { return 0 }
        return EditGeometry.turnDegrees(centre: CGPoint(x: r.midX, y: r.midY), start: press.at, pointer: now, snap: NSEvent.modifierFlags.contains(.shift))
    }

    private func drawAdded(_ gc: inout GraphicsContext, delta: CGSize?) {
        let blue = Self.outline
        for item in added where !(state.draft?.key == key && state.draft?.index == item.index) {
            let r = view(item.rect)
            let selected = state.selectedAdded.map { $0.key == key && $0.index == item.index } ?? false
            let previewing = preview?.ready == true && preview?.index == item.index && preview?.key == key
            if selected, !(previewing && delta != nil) {
                gc.stroke(Path(r), with: .color(blue), lineWidth: 1.5)
                for c in corners(r) { handle(&gc, c) }
            } else if !selected, hover.map({ r.insetBy(dx: -2, dy: -2).contains($0) }) ?? false {
                gc.stroke(Path(r), with: .color(blue.opacity(0.7)), lineWidth: 1)
            }
            if let d = delta, let moved = movedRect(item, d) {
                gc.stroke(Path(moved), with: .color(blue), style: StrokeStyle(lineWidth: previewing ? 1.5 : 1, dash: previewing ? [] : [4, 3]))
            }
        }
    }

    /// Where the item being dragged would go (page space), if one is.
    private func movedRect(_ item: AddedItem, _ d: CGSize) -> CGRect? {
        let r = view(item.rect)
        switch press?.target {
        case .added(let i) where i == item.index: return r.offsetBy(dx: d.width, dy: d.height)
        case .addedCorner(let i, let left, let top) where i == item.index: return cornerDragged(r, left: left, top: top, d: d, keepAspect: item.image != nil)
        default: return nil
        }
    }

    /// The page without the dragged item, and the item's pixels where it is going.
    private func drawMovePreview(_ gc: inout GraphicsContext, delta: CGSize?) {
        guard let pv = preview, pv.key == key, pv.revision == tab.revision || pv.settling != nil,
              let bg = pv.background, let itemImage = pv.item else { return }
        let page = CGRect(origin: .zero, size: pageSize)
        let from: CGRect
        let to: CGRect
        if let settled = pv.settling {
            guard let start = previewFrom else { return }
            from = start
            to = settled
        } else {
            guard let d = delta, let item = added.first(where: { $0.index == pv.index }), let moved = movedRect(item, d) else { return }
            from = view(item.rect)
            to = moved
        }
        gc.draw(Image(decorative: bg, scale: 1), in: page)
        // The item alone, mapped from its box onto the new one (a picture's corner stretches it).
        var inner = gc
        inner.clip(to: Path(to))
        let sx = from.width > 0 ? to.width / from.width : 1, sy = from.height > 0 ? to.height / from.height : 1
        inner.translateBy(x: to.minX - from.minX * sx, y: to.minY - from.minY * sy)
        inner.scaleBy(x: sx, y: sy)
        inner.draw(Image(decorative: itemImage, scale: 1), in: page)
    }

    /// The dragged item's box when the gesture began (kept for the settling frame).
    @State private var previewFrom: CGRect?

    private func drawObjects(_ gc: inout GraphicsContext, delta: CGSize?) {
        guard state.objectsPage == key, !state.objects.isEmpty else { return }
        let all = state.editableObjects(tab, engine: model.engine, page: context.page)
        let move = press?.target == .objects ? (delta ?? .zero) : .zero
        var union = CGRect.null
        for o in all where state.objects.contains(o.object) {
            let r = view(o.rect).offsetBy(dx: move.width, dy: move.height)
            gc.fill(Path(r), with: .color(Self.outline.opacity(0.05)))
            gc.stroke(Path(r), with: .color(Self.outline), lineWidth: 1.5)
            union = union.union(r)
        }
        if state.objects.count > 1, !union.isNull {
            gc.stroke(Path(union.insetBy(dx: -4, dy: -4)), with: .color(Self.outline.opacity(0.7)), lineWidth: 1)
        }
    }

    /// Crop mode: the whole picture faint, the part that will go dimmed, the box kept with a
    /// rule-of-thirds grid and its eight grips (upstream `crop_input`).
    private func drawCrop(_ gc: inout GraphicsContext) {
        guard let c = state.crop, c.key == key else { return }
        let b = view(c.frame), k = view(c.keep).intersection(view(c.frame))
        guard !k.isNull else { return }
        gc.stroke(Path(b.insetBy(dx: -0.5, dy: -0.5)), with: .color(Color(white: 0.78).opacity(0.32)), lineWidth: 1)
        var outside = Path(b)
        outside.addRect(k)
        gc.fill(outside, with: .color(.black.opacity(0.38)), style: FillStyle(eoFill: true))
        for i in 1...2 {
            var grid = Path()
            let x = k.minX + k.width * CGFloat(i) / 3, y = k.minY + k.height * CGFloat(i) / 3
            grid.move(to: CGPoint(x: x, y: k.minY)); grid.addLine(to: CGPoint(x: x, y: k.maxY))
            grid.move(to: CGPoint(x: k.minX, y: y)); grid.addLine(to: CGPoint(x: k.maxX, y: y))
            gc.stroke(grid, with: .color(Self.outline.opacity(0.45)), lineWidth: 1)
        }
        gc.stroke(Path(k.insetBy(dx: -0.75, dy: -0.75)), with: .color(Self.outline), lineWidth: 1.5)
        let held: Int? = if case .crop(let g) = press?.target { g } else { nil }
        for (i, p) in EditGeometry.cropGripPoints(k).enumerated() {
            let hot = held == i || (held == nil && hover.map { hypot($0.x - p.x, $0.y - p.y) < 10 } ?? false)
            handle(&gc, p, filled: hot)
        }
    }

    private func handle(_ gc: inout GraphicsContext, _ p: CGPoint, filled: Bool = false) {
        let r = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
        gc.fill(Path(r), with: .color(filled ? Self.outline : .white))
        gc.stroke(Path(r), with: .color(Self.outline), lineWidth: 1)
    }

    private func corners(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
    }

    private func upright(_ b: TextBlockInfo) -> Bool { abs(b.rotation.truncatingRemainder(dividingBy: 360)) < 0.5 }

    // MARK: Hit testing

    private func paragraphAt(_ p: CGPoint) -> UInt32? {
        blocks.last { view($0.rect).insetBy(dx: -2, dy: -2).contains(p) }?.index
    }

    private func addedAt(_ p: CGPoint) -> UInt32? {
        added.last { view($0.rect).insetBy(dx: -2, dy: -2).contains(p) }?.index
    }

    private func hit(_ p: CGPoint) -> EditPress {
        if let c = state.crop, c.key == key {
            let k = view(c.keep)
            for (i, g) in EditGeometry.cropGripPoints(k).enumerated() where hypot(g.x - p.x, g.y - p.y) <= 10 {
                return .crop(grip: i)
            }
            return k.contains(p) ? .crop(grip: EditGeometry.cropInside) : .cropOutside
        }
        switch tool {
        case .link:
            if let l = links.last(where: { view($0.rect).insetBy(dx: -2, dy: -2).contains(p) }) { return .link(l.index) }
            return .empty
        case .addText, .editText, .select:
            if let s = state.selectedAdded, s.key == key, let item = added.first(where: { $0.index == s.index }) {
                for (i, c) in corners(view(item.rect)).enumerated() where hypot(c.x - p.x, c.y - p.y) <= 6 {
                    return .addedCorner(item.index, left: i % 2 == 0, top: i < 2)
                }
            }
            if let i = addedAt(p) { return .added(i) }
            guard tool == .editText else { return .empty }
            if state.objectsPage == key, !state.objects.isEmpty,
               state.editableObjects(tab, engine: model.engine, page: context.page).contains(where: { state.objects.contains($0.object) && view($0.rect).contains(p) }) {
                return .objects
            }
            if let s = state.selectedImage, s.key == key, let img = images.first(where: { $0.index == s.index }) {
                let r = view(img.rect)
                let knob = EditGeometry.rotateKnob(r).knob
                if hypot(knob.x - p.x, knob.y - p.y) <= 8 { return .imageKnob(img.index) }
                for (i, c) in corners(r).enumerated() where hypot(c.x - p.x, c.y - p.y) <= 6 {
                    return .imageCorner(img.index, left: i % 2 == 0, top: i < 2)
                }
            }
            if let b = blocks.last(where: { view($0.rect).insetBy(dx: -4, dy: -2).contains(p) }) {
                let r = view(b.rect)
                if upright(b), abs(p.x - r.minX) <= 4 { return .paragraphEdge(b.index, left: true) }
                if upright(b), abs(p.x - r.maxX) <= 4 { return .paragraphEdge(b.index, left: false) }
                return .paragraph(b.index)
            }
            if let img = images.last(where: { view($0.rect).contains(p) }) { return .image(img.index) }
            return .empty
        default:
            return .empty
        }
    }

    /// What Shift/⌘-click toggles in a mixed selection: added over text over image.
    private func objectAt(_ p: CGPoint) -> EditObjectRef? {
        let all = state.editableObjects(tab, engine: model.engine, page: context.page).filter { view($0.rect).contains(p) }
        for kind in [EditableKind.added, .text, .image] {
            if let o = all.last(where: { $0.object.kind == kind }) { return o.object }
        }
        return nil
    }

    private func updateCursor(_ p: CGPoint) {
        let quarter = turns % 2 == 1
        switch hit(p) {
        case .added, .objects, .paragraph, .image: (tool == .link ? NSCursor.pointingHand : NSCursor.openHand).set()
        case .link: NSCursor.pointingHand.set()
        case .paragraphEdge: (quarter ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).set()
        case .addedCorner, .imageCorner: NSCursor.crosshair.set()
        case .imageKnob: NSCursor.openHand.set()
        case .crop(let grip):
            if grip == EditGeometry.cropInside {
                NSCursor.openHand.set()
            } else {
                let g = EditGeometry.cropGrips[grip]
                if g.x != 0 && g.y != 0 { NSCursor.crosshair.set() } else if (g.x != 0) != quarter { NSCursor.resizeLeftRight.set() } else { NSCursor.resizeUpDown.set() }
            }
        case .cropOutside: NSCursor.arrow.set()
        case .empty: (tool == .addText ? NSCursor.iBeam : NSCursor.arrow).set()
        }
    }

    // MARK: Gestures

    private var dragDelta: CGSize? {
        guard let press, let now else { return nil }
        let d = CGSize(width: now.x - press.at.x, height: now.y - press.at.y)
        return hypot(d.width, d.height) >= 3 ? d : nil
    }

    private var marquee: CGRect? {
        guard let press, let now, dragDelta != nil else { return nil }
        return CGRect(x: min(press.at.x, now.x), y: min(press.at.y, now.y), width: abs(now.x - press.at.x), height: abs(now.y - press.at.y))
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                let start = toPage(value.startLocation), location = toPage(value.location)
                if press == nil {
                    let shift = NSEvent.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.command)
                    let target = hit(start)
                    press = (start, target, shift)
                    began(target)
                }
                now = location
                if case .crop(let grip) = press?.target, var c = state.crop {
                    let from = c.drag?.from ?? c.keep
                    if c.drag == nil { c.drag = (grip, from) }
                    let d = CGSize(width: (location.x - start.x) / scale, height: (location.y - start.y) / scale)
                    c.keep = EditGeometry.cropDragged(keep: from, frame: c.frame, grip: grip, d: d)
                    state.crop = c
                }
            }
            .onEnded { value in
                defer { press = nil; now = nil }
                guard let p = press else { return }
                let end = toPage(value.location)
                let d = CGSize(width: end.x - p.at.x, height: end.y - p.at.y)
                if case .crop = p.target { state.crop?.drag = nil }
                if hypot(d.width, d.height) < 3 {
                    if preview?.settling == nil { preview = nil }
                    click(at: p.at, target: p.target, shift: p.shift)
                } else {
                    drag(from: p.at, to: end, target: p.target, shift: p.shift, d: d)
                }
            }
    }

    /// A press on an added item: render what its preview needs, once per gesture.
    private func began(_ target: EditPress) {
        let index: UInt32
        switch target {
        case .added(let i): index = i
        case .addedCorner(let i, _, _) where added.first(where: { $0.index == i })?.image != nil: index = i
        default: return
        }
        guard let item = added.first(where: { $0.index == index }) else { return }
        previewFrom = view(item.rect)
        let engine = model.engine, document = tab.id, page = UInt32(context.page), revision = tab.revision
        // Sharp at this zoom, but no larger than a page texture needs.
        let base = context.unrotatedSize == .zero ? context.pointSize : context.unrotatedSize
        let s = Float(min(scale * displayScale, 4096 / max(base.width, base.height, 1)))
        preview = MovePreview(key: key, index: index, revision: revision)
        let wanted = key
        Task {
            let images = await Task.detached { () -> (CGImage?, CGImage?) in
                let bg = (try? engine.addedContentBackground(document: document, page: page, index: index, scale: s)).flatMap(PageRenderer.makeImage)
                let item = (try? engine.addedContentAlone(document: document, page: page, index: index, scale: s)).flatMap(PageRenderer.makeImage)
                return (bg, item)
            }.value
            guard var pv = preview, pv.key == wanted, pv.index == index, pv.revision == revision else { return }
            // Without both rasters the item stays put while dragged (only its outline moves).
            guard images.0 != nil, images.1 != nil else { preview = nil; return }
            pv.background = images.0
            pv.item = images.1
            preview = pv
        }
    }

    private func click(at point: CGPoint, target: EditPress, shift: Bool) {
        let double = lastClick.map { Date().timeIntervalSince($0.time) < 0.5 && $0.target == target } ?? false
        lastClick = (Date(), target)
        if case .crop = target { return }
        if case .cropOutside = target { return }
        if tool == .editText, shift {
            // Shift/⌘-click toggles the object under the pointer in the mixed selection.
            if state.draft != nil || state.paragraph != nil {
                model.toast(String(localized: "Finish or discard the text being edited before selecting several objects."))
                return
            }
            guard let o = objectAt(point) else { return }
            if state.objectsPage != key { state.objects = []; state.objectsPage = key }
            if let i = state.objects.firstIndex(of: o) { state.objects.remove(at: i) } else { state.objects.append(o) }
            state.selectedAdded = nil
            state.selectedImage = nil
            return
        }
        switch target {
        case .link(let i):
            state.selectedLink = (key, i)
            if double, let l = links.first(where: { $0.index == i }) {
                EditContent.openLinkProperties(model, key: key, rect: nil, existing: l)
            }
        case .added(let i), .addedCorner(let i, _, _):
            guard let item = added.first(where: { $0.index == i }) else { return }
            state.applyParagraph(model)
            if let text = item.text, let style = item.style, tool != .select || double {
                // A click with Add text or Edit text opens added text for typing (a double-click
                // with Select).
                if state.draft?.key == key, state.draft?.index == i { return }
                state.finishDraft(model)
                state.clearSelection()
                state.selectedAdded = (key, i)
                state.draft = TextDraft(key: key, index: i, rect: item.rect, text: text, style: style)
            } else {
                state.finishDraft(model)
                state.clearSelection()
                state.selectedAdded = (key, i)
            }
        case .paragraph(let i), .paragraphEdge(let i, _):
            guard let b = blocks.first(where: { $0.index == i }) else { return }
            if state.paragraph?.key == key, state.paragraph?.block.index == i { return }
            state.openParagraph(b, key: key, model: model)
        case .image(let i), .imageCorner(let i, _, _), .imageKnob(let i):
            state.applyParagraph(model)
            state.finishDraft(model)
            state.clearSelection()
            state.selectedImage = (key, i)
        case .objects, .crop, .cropOutside:
            break
        case .empty:
            state.applyParagraph(model)
            if tool == .addText {
                // A click elsewhere keeps the text being typed and starts a new box.
                state.finishDraft(model)
                state.clearSelection()
                let x = Double(point.x / scale), y = Double(point.y / scale)
                let size = state.newTextStyle.size
                let width = min(x + 200, Double(pageSize.width / scale))
                state.draft = TextDraft(key: key, index: nil, rect: EditRect(x0: x, y0: y, x1: max(width, x + 20), y1: y + size * 1.2), text: "", style: state.newTextStyle)
            } else {
                state.finishDraft(model)
                state.clearSelection()
            }
        }
    }

    private func drag(from start: CGPoint, to end: CGPoint, target: EditPress, shift: Bool, d: CGSize) {
        let page = UInt32(context.page)
        switch target {
        case .crop, .cropOutside:
            break
        case .added(let i):
            guard let item = added.first(where: { $0.index == i }) else { return }
            state.selectedAdded = (key, i)
            let r = view(item.rect).offsetBy(dx: d.width, dy: d.height)
            commitMove(i, to: r) { try model.engine.moveAdded(document: tab.id, page: page, index: i, rect: EditRect(r, scale: scale)) }
        case .addedCorner(let i, let left, let top):
            guard let item = added.first(where: { $0.index == i }) else { return }
            let r = cornerDragged(view(item.rect), left: left, top: top, d: d, keepAspect: item.image != nil)
            commitMove(i, to: r) { try model.engine.moveAdded(document: tab.id, page: page, index: i, rect: EditRect(r, scale: scale)) }
        case .paragraph(let i):
            guard state.draft == nil else { return }
            state.applyParagraph(model)
            model.applyEdit(tab) {
                try model.engine.moveObjects(document: tab.id, page: page, objects: [EditObjectRef(kind: .text, index: i)], dx: Double(d.width / scale), dy: Double(d.height / scale))
            }
        case .paragraphEdge(let i, let left):
            guard let b = blocks.first(where: { $0.index == i }) else { return }
            state.applyParagraph(model)
            let r = view(b.rect)
            var f = plainBlockFormat()
            let width = left ? r.width - d.width : r.width + d.width
            f.width = Double(max(8, width) / scale)
            if left { f.moveX = Double(d.width / scale); f.moveY = 0 }
            model.applyEdit(tab) { try model.engine.editTextBlock(document: tab.id, page: page, block: i, text: b.reflowText, format: f) }
        case .image(let i):
            guard let img = images.first(where: { $0.index == i }) else { return }
            state.selectedImage = (key, i)
            let r = view(img.rect).offsetBy(dx: d.width, dy: d.height)
            model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: page, index: i, change: .moveTo(rect: EditRect(r, scale: scale))) }
        case .imageCorner(let i, let left, let top):
            guard let img = images.first(where: { $0.index == i }) else { return }
            let r = cornerDragged(view(img.rect), left: left, top: top, d: d, keepAspect: !NSEvent.modifierFlags.contains(.shift))
            model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: page, index: i, change: .moveTo(rect: EditRect(r, scale: scale))) }
        case .imageKnob(let i):
            guard let img = images.first(where: { $0.index == i }) else { return }
            let r = view(img.rect)
            let degrees = EditGeometry.turnDegrees(centre: CGPoint(x: r.midX, y: r.midY), start: start, pointer: end, snap: NSEvent.modifierFlags.contains(.shift))
            guard abs(degrees) >= 0.05 else { return }
            model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: page, index: i, change: .rotateBy(degrees: degrees)) }
        case .objects:
            state.moveObjects(tab, page: key, dx: Double(d.width / scale), dy: Double(d.height / scale), model: model)
        case .link:
            break
        case .empty:
            let r = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            if tool == .link {
                guard r.width >= 4, r.height >= 4 else { return }
                EditContent.openLinkProperties(model, key: key, rect: EditRect(r, scale: scale), existing: nil)
            } else if tool == .editText {
                // A marquee selects every object it touches (adding to the selection with Shift).
                if state.draft != nil || state.paragraph != nil {
                    model.toast(String(localized: "Finish or discard the text being edited before selecting several objects."))
                    return
                }
                let found = state.editableObjects(tab, engine: model.engine, page: context.page).filter { view($0.rect).intersects(r) }.map(\.object)
                if !shift || state.objectsPage != key { state.objects = [] }
                state.selectedAdded = nil
                state.selectedImage = nil
                state.objectsPage = key
                for o in found where !state.objects.contains(o) { state.objects.append(o) }
                if state.objects.count > Int(maxMoveObjects()) { model.toast(String(localized: "Select at most 1000 objects at a time.")) }
            }
        }
    }

    /// Apply a move of added item `index` to `rect`; its preview stays up until the page raster
    /// shows the item there.
    private func commitMove(_ index: UInt32, to rect: CGRect, _ edit: () throws -> DocumentSummary) {
        if var pv = preview, pv.index == index, pv.ready {
            pv.settling = rect
            preview = pv
        } else {
            preview = nil
        }
        let before = tab.revision
        model.applyEdit(tab) { try edit() }
        if tab.revision == before { preview = nil }
    }

    private func pressIsImage(_ i: UInt32) -> Bool {
        if case .imageCorner(let j, _, _) = press?.target { return i == j }
        return false
    }

    /// The selected image's box while a corner is dragged: proportional unless Shift is held.
    private func draggedImageRect(_ r: CGRect, _ d: CGSize) -> CGRect {
        guard case .imageCorner(_, let left, let top) = press?.target ?? .empty else { return r.offsetBy(dx: d.width, dy: d.height) }
        return cornerDragged(r, left: left, top: top, d: d, keepAspect: !NSEvent.modifierFlags.contains(.shift))
    }

    private func cornerDragged(_ r: CGRect, left: Bool, top: Bool, d: CGSize, keepAspect: Bool) -> CGRect {
        var dx = left ? -d.width : d.width
        var dy = top ? -d.height : d.height
        if keepAspect, r.width > 0, r.height > 0 {
            let k = max(max((r.width + dx) / r.width, (r.height + dy) / r.height), 0.05)
            dx = r.width * k - r.width
            dy = r.height * k - r.height
        }
        var x0 = r.minX, x1 = r.maxX, y0 = r.minY, y1 = r.maxY
        if left { x0 -= dx } else { x1 += dx }
        if top { y0 -= dy } else { y1 += dy }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }

    // MARK: Editors

    /// The inline editors, laid out in page space and turned with the page.
    @ViewBuilder private var editors: some View {
        let shown = (state.draft?.key == key) || (state.paragraph?.key == key)
        if shown {
            ZStack(alignment: .topLeading) {
                if let d = state.draft, d.key == key {
                    AddedTextEditor(draft: d, scale: scale)
                }
                if let p = state.paragraph, p.key == key {
                    ParagraphEditor(draft: p, scale: scale)
                }
            }
            .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
            .rotationEffect(.degrees(Double(turns) * 90))
            .frame(width: viewSize.width, height: viewSize.height)
        }
    }

    /// Crop mode's Remove Crop, Cancel and Done, right-aligned under the box kept (above it when
    /// there's no room below).
    @ViewBuilder private var cropBar: some View {
        if let c = state.crop, c.key == key {
            let k = view(c.keep).applying(toView)
            let below = k.maxY + 36 < viewSize.height || k.minY - 32 < 0
            HStack(spacing: 6) {
                if c.canReset {
                    PillButton(title: String(localized: "Remove Crop")) { state.crop?.keep = c.resetKeep }
                }
                PillButton(title: String(localized: "Cancel")) { state.crop = nil }
                PillButton(title: String(localized: "Done"), isPrimary: true) { state.applyCrop(model) }
            }
            .controlSize(.small)
            .padding(6)
            .floating(in: Capsule())
            .fixedSize()
            .frame(width: max(k.maxX, 280), alignment: .trailing)
            .offset(y: below ? k.maxY + 6 : max(0, k.minY - 40))
        }
    }

    // MARK: Context menu

    @ViewBuilder private var contextMenu: some View {
        if tool == .editText, state.crop == nil, let p = hover, let img = imageUnder(p) {
            imageMenu(img)
        } else if tool == .link, let p = hover, case .link(let i) = hit(p), let l = links.first(where: { $0.index == i }) {
            Button("Link Properties") { EditContent.openLinkProperties(model, key: key, rect: nil, existing: l) }
            Button("Delete") { model.applyEdit(tab) { try model.engine.deleteLink(document: tab.id, page: UInt32(context.page), index: i) } }
        }
    }

    private func imageUnder(_ p: CGPoint) -> PageImageInfo? {
        switch hit(p) {
        case .image(let i), .imageCorner(let i, _, _), .imageKnob(let i): images.first { $0.index == i }
        default: nil
        }
    }

    @ViewBuilder private func imageMenu(_ img: PageImageInfo) -> some View {
        let page = UInt32(context.page), i = img.index
        let edit: (PageImageChange) -> Void = { change in model.applyEdit(tab) { try model.engine.editPageImage(document: tab.id, page: page, index: i, change: change) } }
        Button { EditContent.addNote(model, tab: tab, page: context.page, at: img.rect) } label: { Label("Add a sticky note here", icon: "message") }
        if !img.isForm {
            Button("Crop", systemImage: "crop") {
                state.clearSelection()
                state.selectedImage = (key, i)
                let keep = img.rect.cgRect
                state.crop = CropSession(key: key, index: i, keep: keep, frame: img.frame.cgRect.union(keep), initial: keep, hasCrop: img.hasCrop)
            }
        }
        Button { edit(.rotate(quarterTurns: 3)) } label: { Label("Rotate Counterclockwise", icon: "rotate.left") }
        Button { edit(.rotate(quarterTurns: 1)) } label: { Label("Rotate Clockwise", icon: "rotate.right") }
        Divider()
        Button("Cut Image") {
            if EditContent.copyPageImage(model, page: context.page, index: i) {
                state.selectedImage = nil
                edit(.delete)
            }
        }
        Button("Copy Image") { _ = EditContent.copyPageImage(model, page: context.page, index: i) }
        Button("Paste") { EditContent.pasteImage(model, tab: tab, page: context.page) }
            .disabled(!NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil))
        Divider()
        if !img.isForm, img.hasCrop { Button("Remove crop") { edit(.removeCrop) } }
        Button("Flip horizontal") { edit(.flip(horizontal: true)) }
        Button("Flip vertical") { edit(.flip(horizontal: false)) }
        Menu("Arrange image") {
            Button("Bring to front") { edit(.arrange(order: .bringToFront)) }
            Button("Send to back") { edit(.arrange(order: .sendToBack)) }
            Button("Bring forward") { edit(.arrange(order: .bringForward)) }
            Button("Send backward") { edit(.arrange(order: .sendBackward)) }
        }
        Button("Replace image") { EditContent.replacePageImage(model, page: context.page, index: i) }.disabled(img.isForm)
        Button("Save Image As…") { EditContent.savePageImage(model, page: context.page, index: i) }.disabled(img.isForm)
        Divider()
        Button("Draw freehand") { model.run("comment.ink") }
        Button("Redact Image") { EditContent.redactImage(model, tab: tab, page: context.page, index: i) }
        Divider()
        Button("Create Link…") { EditContent.openLinkProperties(model, key: key, rect: img.rect, existing: nil) }
        Button("Recognize Text…") { EditContent.recognizeText(model, page: context.page) }
        Divider()
        Button("Delete", role: .destructive) {
            state.selectedImage = nil
            edit(.delete)
        }
    }
}

/// The parts of the page the Select tool hands to added content; the rest stays the page's.
private struct HitArea: Shape {
    let rects: [CGRect]
    func path(in _: CGRect) -> Path {
        var p = Path()
        for r in rects { p.addRect(r) }
        return p
    }
}

extension EditRect {
    var cgRect: CGRect { CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) }
}

/// The added-text box: a field drawn in the text's own face, with Done and Discard.
private struct AddedTextEditor: View {
    @Environment(AppModel.self) private var model
    let draft: TextDraft
    let scale: CGFloat
    private var state: EditContentState { EditContentState.shared }

    var body: some View {
        let r = draft.rect.scaled(scale)
        let style = draft.style
        let font = style.family.nsFont(size: max(CGFloat(style.size) * scale, 4), bold: style.bold, italic: style.italic)
        let lines = max(1, draft.text.components(separatedBy: "\n").count)
        let height = max(r.height, CGFloat(Double(lines) * style.size * 1.2) * scale) + 4
        let undrawable = addedTextUndrawable(text: draft.text, style: style)
        VStack(alignment: .leading, spacing: 4) {
            InlineTextEditor(
                text: Binding(get: { state.draft?.text ?? "" }, set: { state.draft?.text = $0 }),
                selection: Binding(get: { state.draft?.selection ?? NSRange() }, set: { state.draft?.selection = $0 }),
                font: font, color: NSColor(style.color.color), alignment: style.align.nsAlignment,
                placeholder: String(localized: "Type text"), accessibilityName: String(localized: "Added text"),
                onCommit: { state.finishDraft(model) }, onCancel: { state.discardDraft() })
                .frame(width: max(r.width, 40), height: height)
                .background(.white)
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Type text").font(Font(font)).foregroundStyle(.gray.opacity(0.7)).allowsHitTesting(false)
                    }
                }
                .overlay(Rectangle().strokeBorder(EditContentOverlay.outline, lineWidth: 1.5).padding(-2))
            HStack(spacing: 4) {
                IconButton("checkmark", help: "Done adding text", size: 24, symbolSize: 11) { state.finishDraft(model) }
                IconButton("xmark", help: "Discard this text (Esc)", size: 24, symbolSize: 11) { state.discardDraft() }
                if let c = undrawable {
                    Text(undrawableMessage(c)).font(Typography.secondary).foregroundStyle(Palette.danger).lineLimit(2)
                }
            }
            .padding(2)
            .background(Palette.window.opacity(0.92), in: Capsule())
        }
        .offset(x: r.minX, y: r.minY)
    }
}

/// The inline paragraph editor over the page with the paragraph taken away.
private struct ParagraphEditor: View {
    @Environment(AppModel.self) private var model
    let draft: ParagraphDraft
    let scale: CGFloat
    private var state: EditContentState { EditContentState.shared }

    var body: some View {
        let r = draft.block.rect.scaled(scale)
        let look = draft.look
        let font = paragraphFont(size: max(CGFloat(look.size) * scale, 4))
        let lines = max(1, draft.text.components(separatedBy: "\n").count)
        let height = max(r.height, CGFloat(Double(lines) * look.size * 1.25) * scale) + 4
        InlineTextEditor(
            text: Binding(get: { state.paragraph?.text ?? "" }, set: { state.paragraph?.text = $0 }),
            selection: Binding(get: { state.paragraph?.selection ?? NSRange() }, set: { state.paragraphSelectionChanged($0, model: model) }),
            font: font, color: NSColor(look.color.color), alignment: look.align.nsAlignment,
            accessibilityName: String(localized: "Paragraph text"),
            onCommit: { state.applyParagraph(model) }, onCancel: { state.cancelParagraph() })
            .frame(width: max(r.width + 4, 40), height: height)
            .overlay(Rectangle().strokeBorder(EditContentOverlay.outline, lineWidth: 1.5).padding(-3))
            .offset(x: r.minX - 2, y: r.minY - 2)
    }

    /// The paragraph's own face when this Mac has it, else the standard family it reads as.
    private func paragraphFont(size: CGFloat) -> NSFont {
        let look = draft.look
        if !draft.familyChosen, draft.resource == nil, let own = NSFont(name: draft.block.font, size: size) {
            var traits: NSFontTraitMask = []
            if look.bold, !draft.block.bold { traits.insert(.boldFontMask) }
            if look.italic, !draft.block.italic { traits.insert(.italicFontMask) }
            return traits.isEmpty ? own : NSFontManager.shared.convert(own, toHaveTrait: traits)
        }
        return look.family.nsFont(size: size, bold: look.bold, italic: look.italic)
    }
}
