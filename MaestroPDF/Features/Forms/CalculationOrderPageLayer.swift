import SwiftUI

/// The calculation order on one page while its panel is open: each field's step, and for the field
/// in focus (under the pointer in the list or on the page, else the selected one) arrows from the
/// fields it reads and to the fields that read it, with unrelated fields faded
/// (upstream `calc_order_ui::paint_page`, `paint_trace`).
struct CalculationOrderPageLayer: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let page: Int
    let geometry: FormGeometry
    let widgets: [(FormFieldInfo, FormWidgetInfo)]
    let size: CGSize

    struct Placed {
        let name: String
        let object: UInt64
        let rect: CGRect
    }

    var body: some View {
        if let info = state.calculation(tab, engine: model.engine) {
            let placed = onPage
            let focus = state.hideLinks ? nil : focusField
            let shown = focus.map { f in info.links.filter { reads(f, $0) || $0.from == f.name } } ?? []
            let readNames = Set(shown.filter { l in focus.map { reads($0, l) } ?? false }.map(\.from))
            let readers = Set(shown.filter { $0.from == focus?.name }.map(\.reader))
            let related: (Placed) -> Bool = { p in
                guard let focus else { return false }
                return isFocus(focus, p.name, p.object) || readNames.contains(p.name) || readers.contains(p.object)
            }
            ZStack(alignment: .topLeading) {
                if let focus {
                    ForEach(Array(placed.enumerated()), id: \.offset) { _, p in
                        let r = p.rect.insetBy(dx: -1, dy: -1)
                        if !related(p) {
                            Rectangle().fill(Color.white.opacity(150 / 255.0)).frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                        } else {
                            RoundedRectangle(cornerRadius: 2, style: .continuous).stroke(FormPageColors.linkOK, lineWidth: isFocus(focus, p.name, p.object) ? 2 : 1)
                                .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                        }
                    }
                    Canvas { context, _ in
                        let byName = Dictionary(placed.map { ($0.name, $0.rect) }, uniquingKeysWith: { a, _ in a })
                        let byObject = Dictionary(placed.map { ($0.object, $0.rect) }, uniquingKeysWith: { a, _ in a })
                        for link in shown {
                            guard let a = byName[link.from], let b = byObject[link.reader] else { continue }
                            Self.arrow(&context, from: a, to: b, tone: link.tone, zoom: min(max(geometry.scale, 0.5), 3))
                        }
                    }
                    .frame(width: size.width, height: size.height)
                }
                ForEach(steps(info, placed: placed, related: focus == nil ? nil : related), id: \.index) { step in
                    stepBadge(step.index + 1, tone: step.tone, at: step.rect)
                }
                if let focus {
                    // Pinned to the top of the viewport: drawn by the page under that spot.
                    GeometryReader { proxy in
                        if let visible = proxy.bounds(of: .scrollView),
                           let at = Self.pillCenter(visible: visible, page: size, gap: tab.showGaps ? Metrics.pageGap : 2, columns: tab.layout.isTwoUp),
                           let trace = try? model.engine.formCalcTrace(document: tab.id, name: focus.name, object: focus.object) {
                            tracePill(trace, room: max(visible.width - 220, 0))
                                .position(at)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .allowsHitTesting(false)
        }
    }

    /// The field under the pointer on the page, for the next draw (set by the page layer's hover).
    static func hover(_ state: FormDocState, widgets: [(FormFieldInfo, FormWidgetInfo)], geometry: FormGeometry, at point: CGPoint?) {
        let hit = point.flatMap { p in widgets.last { $0.1.view.map { geometry.toOverlay($0).contains(p) } ?? false } }
        let new = hit.map { (name: $0.0.name, object: $0.0.object) }
        if new?.name != state.calcHoverPage?.name || new?.object != state.calcHoverPage?.object { state.calcHoverPage = new }
    }

    /// Each field's first visible widget on this page.
    private var onPage: [Placed] {
        var seen = Set<String>()
        var out: [Placed] = []
        for (f, w) in widgets where !w.hidden {
            guard let v = w.view, seen.insert(f.name + "#\(f.object)").inserted else { continue }
            out.append(Placed(name: f.name, object: f.object, rect: geometry.toOverlay(v)))
        }
        return out
    }

    private var focusField: (name: String, object: UInt64?)? {
        if let r = state.calcHoverRow { return (r.name, r.object) }
        if let p = state.calcHoverPage { return (p.name, p.object) }
        if let s = state.selected { return (s.name, nil) }
        return nil
    }

    private func isFocus(_ f: (name: String, object: UInt64?), _ name: String, _ object: UInt64) -> Bool {
        f.name == name && (f.object == nil || f.object == object)
    }

    private func reads(_ f: (name: String, object: UInt64?), _ l: FormCalcLink) -> Bool { isFocus(f, l.to, l.reader) }

    private struct Step { let index: Int; let rect: CGRect; let tone: FormCalcTone }

    /// The steps shown: with a focus, those of related fields; without, those whose place is wrong.
    private func steps(_ info: FormCalcInfo, placed: [Placed], related: ((Placed) -> Bool)?) -> [Step] {
        let byObject = Dictionary(placed.map { ($0.object, $0) }, uniquingKeysWith: { a, _ in a })
        return info.rows.enumerated().compactMap { k, row in
            guard let p = byObject[row.object] else { return nil }
            if let related { guard related(p) else { return nil } } else { guard row.tone != .ok || !row.listed else { return nil } }
            return Step(index: k, rect: p.rect, tone: row.tone)
        }
    }

    private func stepBadge(_ n: Int, tone: FormCalcTone, at r: CGRect) -> some View {
        let zoom = min(max(geometry.scale, 0.5), 3)
        let radius = min(min(max(8 * zoom, 6.5), 10), max(r.height * 0.6, 5))
        return Text("\(n)")
            .font(.app(radius * 1.1, .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .frame(width: radius * 2, height: radius * 2)
            .background(Self.colour(tone), in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 1.5))
            .offset(x: r.minX - radius, y: r.minY - radius)
    }

    /// Where, in this page's coordinates, the trace pill's centre goes: centred in the viewport
    /// 26 points below its top (upstream `paint_trace`), when that spot is on this page or in the
    /// half of the gap next to it; `nil` when another page draws it. `visible` is the viewport in
    /// this page's coordinates.
    static func pillCenter(visible: CGRect, page: CGSize, gap: CGFloat, columns twoUp: Bool) -> CGPoint? {
        let p = CGPoint(x: visible.midX, y: visible.minY + 26)
        let half = gap / 2
        guard p.y >= -half, p.y < page.height + half else { return nil }
        // Side by side, the page under the viewport's centre line draws it.
        if twoUp, !(p.x >= -half && p.x < page.width + half) { return nil }
        return p
    }

    private func tracePill(_ text: String, room: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(icon: Symbols.name(for: "move-right")).foregroundStyle(FormPageColors.linkOK)
            Text(text).lineLimit(1).truncationMode(.tail)
        }
        .font(Typography.body)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .floating(in: Capsule())
        .frame(maxWidth: max(room + 46, 80))
        .fixedSize(horizontal: false, vertical: true)
    }

    static func colour(_ tone: FormCalcTone) -> Color {
        switch tone {
        case .ok: FormPageColors.step
        case .late: FormPageColors.linkLate
        case .loop, .missing: FormPageColors.linkLoop
        }
    }

    /// An arrow from field `a` to field `b` (upstream `calc_order_ui::arrow`): dashed when late, red
    /// in a loop; fields above each other link out to the right, side by side over the top.
    static func arrow(_ context: inout GraphicsContext, from a: CGRect, to b: CGRect, tone: FormCalcTone, zoom: CGFloat) {
        let colour: Color = tone == .ok ? FormPageColors.linkOK : (tone == .late ? FormPageColors.linkLate : FormPageColors.linkLoop)
        let gap = CGSize(width: b.midX - a.midX, height: b.midY - a.midY)
        let length = hypot(gap.width, gap.height)
        let overlap = { (a0: CGFloat, a1: CGFloat, b0: CGFloat, b1: CGFloat) in min(a1, b1) - max(a0, b0) }
        var start: CGPoint, c1: CGPoint, c2: CGPoint, end: CGPoint
        if length < 1 {
            let bow = 24 * zoom
            start = CGPoint(x: a.maxX, y: a.midY - 4); end = CGPoint(x: a.maxX, y: a.midY + 4)
            c1 = CGPoint(x: start.x + bow, y: start.y - bow * 0.6); c2 = CGPoint(x: end.x + bow, y: end.y + bow * 0.6)
        } else if overlap(a.minX, a.maxX, b.minX, b.maxX) > 0 {
            start = CGPoint(x: a.maxX + 2, y: a.midY - 3); end = CGPoint(x: b.maxX + 2, y: b.midY + 3)
            let bow = min(18 * zoom + abs(end.y - start.y) * 0.3, 140)
            c1 = CGPoint(x: start.x + bow, y: start.y); c2 = CGPoint(x: end.x + bow, y: end.y)
        } else if overlap(a.minY, a.maxY, b.minY, b.maxY) > 0 {
            start = CGPoint(x: a.midX - 3, y: a.minY - 2); end = CGPoint(x: b.midX + 3, y: b.minY - 2)
            let bow = min(14 * zoom + abs(end.x - start.x) * 0.25, 100)
            c1 = CGPoint(x: start.x, y: start.y - bow); c2 = CGPoint(x: end.x, y: end.y - bow)
        } else {
            let dir = CGSize(width: gap.width / length, height: gap.height / length)
            start = edge(a, dir, 2); end = edge(b, CGSize(width: -dir.width, height: -dir.height), 2)
            let span = hypot(end.x - start.x, end.y - start.y)
            let bend = CGSize(width: dir.height * min(span * 0.18, 60), height: -dir.width * min(span * 0.18, 60))
            c1 = CGPoint(x: start.x + (end.x - start.x) / 3 + bend.width, y: start.y + (end.y - start.y) / 3 + bend.height)
            c2 = CGPoint(x: start.x + (end.x - start.x) * 2 / 3 + bend.width, y: start.y + (end.y - start.y) * 2 / 3 + bend.height)
        }
        var back = CGSize(width: end.x - c2.x, height: end.y - c2.y)
        let bl = hypot(back.width, back.height)
        back = bl > 0.001 ? CGSize(width: back.width / bl, height: back.height / bl) : CGSize(width: -1, height: 0)
        let head: CGFloat = 9
        let base = CGPoint(x: end.x - back.width * head, y: end.y - back.height * head)
        var path = Path()
        path.move(to: start)
        path.addCurve(to: base, control1: c1, control2: c2)
        let style = tone == .late ? StrokeStyle(lineWidth: 1.75, dash: [5, 4]) : StrokeStyle(lineWidth: 1.75)
        context.stroke(path, with: .color(colour), style: style)
        let side = CGSize(width: -back.height * 4.5, height: back.width * 4.5)
        var tip = Path()
        tip.move(to: end)
        tip.addLine(to: CGPoint(x: base.x + side.width, y: base.y + side.height))
        tip.addLine(to: CGPoint(x: base.x - side.width, y: base.y - side.height))
        tip.closeSubpath()
        context.fill(tip, with: .color(colour))
    }

    private static func edge(_ r: CGRect, _ dir: CGSize, _ out: CGFloat) -> CGPoint {
        let along = { (h: CGFloat, d: CGFloat) in abs(d) > 1e-6 ? h / abs(d) : .infinity }
        let t = min(along(r.width / 2, dir.width), along(r.height / 2, dir.height))
        return CGPoint(x: r.midX + dir.width * (t + out), y: r.midY + dir.height * (t + out))
    }
}
