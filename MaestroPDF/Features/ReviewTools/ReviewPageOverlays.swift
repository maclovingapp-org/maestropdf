import AppKit
import SwiftUI

/// The colour measurements are drawn in on the page (the upstream app's measure blue).
private let measureInk = Color(nsColor: .systemBlue)

extension PageContext {
    /// A display point (view points, top-left, before the view rotation) in this page view.
    func place(_ p: DisplayPoint) -> CGPoint { overlayPoint(CGPoint(x: p.x, y: p.y)) }
    func place(_ r: DisplayRect) -> CGRect { overlayRect(x0: r.x, y0: r.y, x1: r.x + r.width, y1: r.y + r.height) }
    /// A page-view location as a display point.
    func display(_ p: CGPoint) -> DisplayPoint {
        let v = viewSpacePoint(p)
        return DisplayPoint(x: v.x, y: v.y)
    }
}

private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
private func distance(_ a: DisplayPoint, _ b: DisplayPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

/// Tracks clicks so a second click close in time and place reads as a double-click.
@MainActor
private final class ClickClock {
    static let shared = ClickClock()
    private var last: (time: TimeInterval, point: CGPoint, page: Int)?

    func isDouble(at point: CGPoint, page: Int) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        defer { last = (now, point, page) }
        guard let last else { return false }
        return last.page == page && now - last.time <= NSEvent.doubleClickInterval && distance(last.point, point) <= 4
    }
}

// MARK: - Measure

/// The Measure tools on one page: crosshair, snapped vertices, the live path and reading
/// (upstream `measure_ui::page_input`).
struct MeasureOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    private var tool: MeasureTool? {
        guard model.activeTab?.id == context.tab.id, case .measure(let name) = model.quickTool else { return nil }
        return MeasureTool(rawValue: name)
    }

    var body: some View {
        if let tool {
            let state = ReviewToolsStore.shared.measureState(context.tab)
            MeasureLayer(context: context, tool: tool, state: state)
        }
    }
}

private struct MeasureLayer: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    let tool: MeasureTool
    @Bindable var state: MeasureState

    var body: some View {
        Canvas { gc, _ in draw(in: &gc) }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location): hover(location)
                case .ended:
                    if state.hoverPage == context.page { state.hover = nil; state.snapKind = nil; state.hoverPage = nil }
                }
            }
            .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
            .gesture(SpatialTapGesture(coordinateSpace: .local).onEnded { value in click(value.location) })
            .onAppear {
                MeasureKeys.install(model)
                if state.tool != tool { state.cancel(); state.tool = tool }
            }
            .onChange(of: tool) { _, new in if state.tool != new { state.cancel(); state.tool = new } }
            .accessibilityLabel(Text("Measuring area"))
    }

    // MARK: Pointer

    private func hover(_ location: CGPoint) {
        let at = context.display(location)
        let shift = NSEvent.modifierFlags.contains(.shift)
        let last = state.page == context.page ? state.points.last : nil
        var point = at
        var kind: MeasureSnapKind?
        if state.snapEnabled || (shift && last != nil) {
            if let snap = try? model.engine.measureSnap(
                document: context.tab.id, page: UInt32(context.page), at: at, tolerance: state.sensitivity / max(context.scale, 1e-6),
                snap: state.snapEnabled ? state.snaps : nil, last: shift ? last : nil) {
                point = snap.point
                kind = snap.kind
                if let w = snap.warning { state.error = w }
            }
        }
        state.hover = point
        state.hoverPage = context.page
        state.snapKind = kind
        updateReading()
    }

    private func click(_ location: CGPoint) {
        hover(location)
        guard let point = state.hover else { return }
        let double = ClickClock.shared.isDouble(at: location, page: context.page)
        let page = context.page
        let tab = context.tab
        guard (try? model.engine.measureAllowed(document: tab.id)) == true else { return }
        if state.page != page {
            state.cancel()
            state.page = page
        }
        if state.points.isEmpty {
            do {
                state.scale = try model.engine.measureScaleAt(document: tab.id, page: UInt32(page), at: point, perPoint: MeasureDisplayUnit.perPoint, unit: MeasureDisplayUnit.label)
                state.error = nil
            } catch {
                state.error = error.reviewMessage
                return
            }
        }
        let closes = tool == .area && state.points.count >= 3 && state.points.first.map { distance(context.place($0), location) <= 6 } == true
        let repeats = state.points.last.map { distance($0, point) < 1e-6 } == true
        if !closes, !repeats, state.points.count < 2048 { state.points.append(point) }
        let finishes = closes || ((tool == .distance || tool == .calibrate) && state.points.count == 2)
        if finishes {
            MeasureKeys.finish(model, tab: tab, state: state, tool: tool)
        } else if double, tool == .perimeter || tool == .area, !state.points.isEmpty {
            MeasureKeys.finish(model, tab: tab, state: state, tool: tool)
        }
        updateReading()
    }

    private func updateReading() {
        guard state.page == context.page, !state.points.isEmpty, let scale = state.scale else { return }
        var points = state.points
        if let p = state.hover, state.hoverPage == context.page, points.last.map({ distance($0, p) > 1e-6 }) ?? true { points.append(p) }
        do {
            state.reading = try model.engine.measureReading(document: context.tab.id, page: UInt32(context.page), kind: tool.kind, points: points, scale: scale)
        } catch {
            state.error = error.reviewMessage
        }
    }

    // MARK: Drawing

    private func draw(in gc: inout GraphicsContext) {
        guard state.page == context.page, !state.points.isEmpty else {
            drawSnap(in: &gc)
            return
        }
        var points = state.points.map(context.place)
        if let h = state.hover, state.hoverPage == context.page {
            let p = context.place(h)
            if points.last.map({ distance($0, p) > 1e-6 }) ?? true { points.append(p) }
        }
        var path = Path()
        path.addLines(points)
        if tool == .area, points.count > 2, let first = points.first { path.addLine(to: first) }
        gc.stroke(path, with: .color(measureInk), lineWidth: 1.5)
        for p in points {
            gc.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(measureInk))
        }
        drawSnap(in: &gc)
        if let h = state.hover, state.hoverPage == context.page, let reading = state.reading {
            let p = context.place(h)
            gc.draw(Text(reading.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(measureInk), at: CGPoint(x: p.x + 12, y: p.y + 12), anchor: .topLeading)
        }
    }

    private func drawSnap(in gc: inout GraphicsContext) {
        guard let h = state.hover, state.hoverPage == context.page, let kind = state.snapKind else { return }
        let p = context.place(h)
        gc.stroke(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(Palette.success), lineWidth: 1)
        let name: String = switch kind {
        case .endpoint: String(localized: "Endpoint")
        case .midpoint: String(localized: "Midpoint")
        case .intersection: String(localized: "Intersection")
        case .path: String(localized: "Path")
        }
        gc.draw(Text(name).font(.system(size: 11)).foregroundStyle(measureInk), at: CGPoint(x: p.x + 10, y: p.y - 10), anchor: .bottomLeading)
    }
}

/// Enter, Backspace and Escape while measuring (unless a text field has the keys).
@MainActor
enum MeasureKeys {
    private static var monitor: Any?

    static func install(_ model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            let code = event.keyCode
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let model else { return false }
                return handle(model, keyCode: code)
            }
            return consumed ? nil : event
        }
    }

    private static func handle(_ model: AppModel, keyCode: UInt16) -> Bool {
        guard let tab = model.activeTab, case .measure(let name) = model.quickTool, let tool = MeasureTool(rawValue: name) else { return false }
        if NSApp.keyWindow?.firstResponder is NSText { return false }
        let state = ReviewToolsStore.shared.measureState(tab)
        switch keyCode {
        case 53: // Escape
            state.cancel()
            return true
        case 36, 76: // Return, Enter
            guard !state.points.isEmpty, tool == .perimeter || tool == .area else { return false }
            finish(model, tab: tab, state: state, tool: tool)
            return true
        case 51: // Delete (Backspace)
            guard !state.points.isEmpty else { return false }
            state.points.removeLast()
            return true
        default:
            return false
        }
    }

    /// Calibrate sets the drawing scale's page side; the others save a measurement.
    static func finish(_ model: AppModel, tab: DocumentTab, state: MeasureState, tool: MeasureTool) {
        guard let page = state.page else { return }
        if tool == .calibrate {
            if state.points.count == 2 {
                let unit = MeasureMath.pageUnit(picked: state.pageUnit, unit: state.unit, display: MeasureDisplayUnit.label)
                state.drawingPoints = hypot(state.points[1].x - state.points[0].x, state.points[1].y - state.points[0].y) / MeasureMath.points(unit)
            }
            state.cancel()
            return
        }
        let minimum = tool == .area ? 3 : 2
        guard state.points.count >= minimum else {
            state.error = String(localized: "This measurement needs at least \(minimum) points.")
            return
        }
        guard let scale = state.scale else { return }
        let points = state.points
        let label = state.label
        state.cancel()
        model.applyReviewEdit(tab) {
            try model.engine.measureAdd(document: tab.id, page: UInt32(page), kind: tool.kind, points: points, scale: scale, label: label, author: ReviewToolsStore.author)
        }
    }
}

// MARK: - Stamps

/// The Stamp tool on one page: a click places the chosen stamp centred on it, then the tool goes
/// back to selecting (upstream `stamps_ui::place`).
struct StampOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    private var active: Bool {
        guard model.activeTab?.id == context.tab.id else { return false }
        switch model.quickTool {
        case .stamp, .customStamp: return true
        default: return false
        }
    }

    var body: some View {
        if active {
            Color.clear
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
                .gesture(SpatialTapGesture(coordinateSpace: .local).onEnded { value in place(at: value.location) })
                .accessibilityLabel(Text("Stamp placement area"))
        }
    }

    private func place(at location: CGPoint) {
        let tab = context.tab
        let at = context.display(location)
        let store = ReviewToolsStore.shared
        guard (try? model.engine.measureAllowed(document: tab.id)) == true else { return }
        switch model.quickTool {
        case .stamp(let id):
            model.applyReviewEdit(tab) { try model.engine.placeStamp(document: tab.id, page: UInt32(context.page), id: id, center: at, author: ReviewToolsStore.author) }
        case .customStamp(let i):
            guard store.customStamps.indices.contains(i) else { return }
            let s = store.customStamps[i]
            let file = CustomStampFile(name: s.name, file: s.file, page: s.page, bytes: s.data)
            model.applyReviewEdit(tab) { try model.engine.placeCustomStamp(document: tab.id, page: UInt32(context.page), stamp: file, at: at, author: ReviewToolsStore.author) }
        default:
            return
        }
        model.quickTool = .select
    }
}

// MARK: - Compare shading and finding flashes

/// The comparison's shading on the new file's pages and, when open, the old file's.
struct CompareShadingOverlay: View {
    let context: PageContext

    var body: some View {
        let store = ReviewToolsStore.shared
        if let c = store.comparison, c.new == context.tab.id || c.old == context.tab.id {
            let marks = CompareShading.marks(c, old: c.old == context.tab.id && c.new != context.tab.id).filter { $0.page == context.page }
            Canvas { gc, _ in
                for m in marks {
                    let r = context.place(m.rect)
                    gc.fill(Path(r), with: .color(m.color.opacity(0.28)))
                    gc.stroke(Path(r), with: .color(m.color.opacity(0.8)), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A finding or change located on its page: a short-lived outline (upstream `view.flash`).
struct FlashOverlay: View {
    let context: PageContext

    var body: some View {
        if let f = ReviewFlash.shared.current, f.document == context.tab.id, f.page == context.page {
            let r = context.place(f.rect).insetBy(dx: -3, dy: -3)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(Palette.marker, lineWidth: 2)
                .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Palette.marker.opacity(0.12)))
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
                .allowsHitTesting(false)
                .transition(.opacity)
                .accessibilityHidden(true)
        }
    }
}

@MainActor
@Observable
final class ReviewFlash {
    static let shared = ReviewFlash()
    struct Flash: Equatable {
        let id = UUID()
        let document: UInt64
        let page: Int
        let rect: DisplayRect
    }
    var current: Flash?

    func show(document: UInt64, page: Int, rect: DisplayRect) {
        let flash = Flash(document: document, page: page, rect: rect)
        current = flash
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if current?.id == flash.id { withAnimation(Motion.presenting(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, Motion.fade)) { current = nil } }
        }
    }
}

/// One half's shading: its side of the text changes (the old file has no side of an insertion) and
/// the visual differences no text change there covers (upstream `compare_ui::shading`).
enum CompareShading {
    struct Mark {
        let page: Int
        let rect: DisplayRect
        let color: Color
    }

    static func colour(_ kind: CompareChangeKind) -> Color {
        let c = changeColour(kind: kind)
        guard c.count == 3 else { return Palette.marker }
        return Color(.sRGB, red: Double(c[0]), green: Double(c[1]), blue: Double(c[2]))
    }

    /// Visual differences are shaded orange.
    static let visual = Color(nsColor: .systemOrange)

    static func marks(_ s: CompareState, old: Bool) -> [Mark] {
        func overlaps(_ p: Int, _ r: DisplayRect, _ marks: [Mark]) -> Bool {
            marks.contains { m in
                m.page == p && m.rect.x <= r.x + r.width && r.x <= m.rect.x + m.rect.width && m.rect.y <= r.y + r.height && r.y <= m.rect.y + m.rect.height
            }
        }
        var text: [Mark] = []
        for ch in s.result.changes where !(old && ch.kind == .inserted) {
            let side = old ? ch.old : ch.new
            text += side.rects.map { Mark(page: Int(side.page), rect: $0, color: colour(ch.kind)) }
        }
        var visualMarks: [Mark] = []
        for v in s.result.visual {
            guard let r = old ? v.oldRect : v.rect else { continue }
            let p = Int(v.page)
            if !overlaps(p, r, text), !(old && overlaps(p, r, visualMarks)) { visualMarks.append(Mark(page: p, rect: r, color: visual)) }
        }
        var out = s.showText ? text : []
        if s.showVisual { out += visualMarks }
        return out
    }
}
