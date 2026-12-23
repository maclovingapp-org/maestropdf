import AppKit
import SwiftUI

/// Keeping a card in place while a grid of equal cells is zoomed (upstream `organize_grid` and
/// `combine_grid` `zoom_anchor`): the card under the pointer, or else the first in view, stays
/// as far below the top of the view as it was.
enum GridZoomAnchor {
    /// The grid's shape: cells of `cell` size in `cols` columns, starting `top` below the
    /// content's top and `left` from its leading edge, with `bottom` room under the last row.
    struct Layout: Equatable {
        var count: Int
        var cols: Int
        var cell: CGSize
        var top: CGFloat
        var left: CGFloat
        var bottom: CGFloat

        var rows: Int { cols > 0 ? (count + cols - 1) / cols : 0 }
        var contentHeight: CGFloat { top + CGFloat(rows) * cell.height + bottom }
        func cellTop(_ index: Int) -> CGFloat { top + CGFloat(index / max(cols, 1)) * cell.height }

        /// The cell at `p` (content coordinates), if any.
        func index(at p: CGPoint) -> Int? {
            guard cols > 0, cell.width > 0, cell.height > 0, p.y >= top, p.x >= left else { return nil }
            let row = Int(((p.y - top) / cell.height).rounded(.down))
            let col = Int(((p.x - left) / cell.width).rounded(.down))
            let index = row * cols + col
            return col < cols && index < count ? index : nil
        }
    }

    /// The cell to keep and how far its top is below the view's top (`offset` is the scroll
    /// position; `pointer` is in content coordinates, `nil` when it isn't over the grid).
    static func pick(pointer: CGPoint?, layout l: Layout, offset: CGFloat) -> (index: Int, above: CGFloat)? {
        guard l.count > 0, l.cols > 0, l.cell.width > 0, l.cell.height > 0 else { return nil }
        if let p = pointer, let index = l.index(at: p) {
            return (index, l.cellTop(index) - offset)
        }
        let row = max(0, Int(((offset - l.top) / l.cell.height).rounded(.down)))
        let index = min(row * l.cols, l.count - 1)
        return (index, l.cellTop(index) - offset)
    }

    /// Where to scroll so cell `index` is again `above` below the view's top at the new size;
    /// kept within what can be scrolled to, so zooming out at the bottom shows no gap.
    static func offset(index: Int, above: CGFloat, layout l: Layout, viewport: CGFloat) -> CGFloat {
        let y = l.cellTop(index) - above
        return max(0, min(y, l.contentHeight - viewport))
    }
}

/// Middle-button drag pans a scroll view on the Mac (upstream `autoscroll.rs` `update_drag`;
/// latched auto-scroll is Linux only): the content follows the pointer, or moves against it
/// with Settings ▸ Invert middle-button drag.
enum MiddlePan {
    /// The new scroll position after the pointer moved `down` points (negative: up).
    static func offset(from offset: CGFloat, pointerDown down: CGFloat, invert: Bool, maxOffset: CGFloat) -> CGFloat {
        let moved = invert ? offset + down : offset - down
        return max(0, min(moved, max(0, maxOffset)))
    }
}

/// Where events land in a view: an AppKit view laid behind the SwiftUI one (same frame) turns a
/// window point into the view's own top-left coordinates.
@MainActor
final class GridProbe {
    fileprivate weak var view: NSView?

    /// The event's point in the view, `nil` when it is outside it or in another window.
    func point(of event: NSEvent) -> CGPoint? {
        guard let view, let window = view.window, event.window === window, window.attachedSheet == nil else { return nil }
        let p = view.convert(event.locationInWindow, from: nil)
        return view.bounds.contains(p) ? p : nil
    }
}

private final class FlippedProbeView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Put it in a `.background` of the view the probe measures.
struct GridProbeView: NSViewRepresentable {
    let probe: GridProbe

    func makeNSView(context: Context) -> NSView {
        let view = FlippedProbeView()
        probe.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { probe.view = view }
}

/// Follows the middle mouse button over the probed view: `pan` gets how far the pointer moved
/// down since the last event. The events are consumed while the button is held, so the
/// controls under it don't react.
@MainActor
final class MiddlePanMonitor {
    private var monitor: Any?
    private var last: CGPoint?

    func install(probe: GridProbe, active: @escaping @MainActor () -> Bool, pan: @escaping @MainActor (CGFloat) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseDragged, .otherMouseUp]) { [weak self] event in
            guard event.buttonNumber == 2 else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                let p = event.locationInWindow
                switch event.type {
                case .otherMouseDown:
                    guard active(), probe.point(of: event) != nil else { return false }
                    self.last = p
                    NSCursor.closedHand.push()
                    return true
                case .otherMouseDragged:
                    guard let last = self.last else { return false }
                    self.last = p
                    pan(last.y - p.y)
                    return true
                default:
                    guard self.last != nil else { return false }
                    self.last = nil
                    NSCursor.pop()
                    return true
                }
            }
            return consumed ? nil : event
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if last != nil { NSCursor.pop() }
        last = nil
    }
}

/// Runs `select` with the point (in the probed view) of a right-click or a Control-click before
/// the context menu opens, so the item under the pointer is selected while the menu shows
/// (upstream changes the selection when its menu opens).
@MainActor
final class SecondaryClickMonitor {
    private var monitor: Any?

    func install(probe: GridProbe, _ select: @escaping @MainActor (CGPoint) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            if event.type == .leftMouseDown, !event.modifierFlags.contains(.control) { return event }
            MainActor.assumeIsolated {
                if let p = probe.point(of: event) { select(p) }
            }
            return event
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
