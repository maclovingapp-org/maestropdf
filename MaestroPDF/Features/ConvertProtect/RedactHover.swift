import AppKit
import SwiftUI

/// A redaction mark shows its hover fill (Redaction Tool Properties ▸ "Fill colour on hover")
/// while the pointer is over it, with any tool, so the marked area reads before anything is
/// applied (upstream `comments::paint_page`). The layer never takes a press: it only follows
/// the pointer.
struct RedactHoverOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var pointer: CGPoint?
    @State private var areas: [RedactHoverArea] = []
    @State private var areasRevision = -1

    var body: some View {
        if model.activeTab?.id == context.tab.id, context.tab.summary.annotationCount > 0 {
            ZStack(alignment: .topLeading) {
                PassivePointerTracker { pointer = $0 }
                if let pointer, let rects = hovered(at: pointer) {
                    let prefs = CP.state.redactPrefs
                    let fill = RedactHoverStyle.color(prefs.hoverFill, opacity: prefs.opacity)
                    ForEach(Array(rects.enumerated()), id: \.offset) { _, r in
                        Rectangle()
                            .fill(fill)
                            .frame(width: r.width, height: r.height)
                            .offset(x: r.minX, y: r.minY)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The overlay rectangles of the redaction mark under `p`, when the top comment there is one.
    private func hovered(at p: CGPoint) -> [CGRect]? {
        guard NSEvent.pressedMouseButtons == 0 else { return nil }
        if areasRevision != context.tab.revision {
            DispatchQueue.main.async { reload() }
        }
        let v = context.viewSpacePoint(p)
        let top = RedactHoverStyle.top(areas, at: v)
        guard let top, top.redaction else { return nil }
        return RedactGeometry.rects(top.rects).map { context.overlayRect(x0: $0.minX, y0: $0.minY, x1: $0.maxX, y1: $0.maxY) }
    }

    private func reload() {
        guard areasRevision != context.tab.revision else { return }
        areasRevision = context.tab.revision
        areas = (try? model.engine.redactionHoverAreas(document: context.tab.id, page: UInt32(context.page))) ?? []
    }
}

enum RedactHoverStyle {
    /// The topmost comment (the last drawn) whose area, grown by 3 points, holds the view-space
    /// point `p` (upstream `comment_at`).
    static func top(_ areas: [RedactHoverArea], at p: CGPoint) -> RedactHoverArea? {
        areas.last { area in RedactGeometry.rects(area.rects).contains { $0.insetBy(dx: -3, dy: -3).contains(p) } }
    }

    static func color(_ rgb: [Double], opacity: Double) -> Color {
        guard rgb.count == 3 else { return Palette.danger.opacity(min(max(opacity, 0), 1)) }
        return Color(.sRGB, red: rgb[0], green: rgb[1], blue: rgb[2], opacity: min(max(opacity, 0), 1))
    }
}

/// Follows the pointer over its frame through a tracking area, without taking clicks (its hit
/// test finds nothing), so the layers under it keep their gestures.
private struct PassivePointerTracker: NSViewRepresentable {
    let onMove: (CGPoint?) -> Void

    func makeNSView(context: Context) -> TrackerView {
        let v = TrackerView()
        v.onMove = onMove
        return v
    }

    func updateNSView(_ view: TrackerView, context: Context) { view.onMove = onMove }

    final class TrackerView: NSView {
        var onMove: ((CGPoint?) -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        override func mouseMoved(with event: NSEvent) { report(event) }
        override func mouseEntered(with event: NSEvent) { report(event) }
        override func mouseExited(with event: NSEvent) { onMove?(nil) }

        private func report(_ event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            onMove?(bounds.contains(p) ? p : nil)
        }
    }
}
