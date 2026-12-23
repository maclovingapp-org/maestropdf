import CoreGraphics
import Foundation

/// Maps the engine's view space (the displayed page in points, top-left origin, before the app's
/// own view rotation) to an overlay's coordinates and back, including `DocumentTab.viewRotation`.
struct FormGeometry {
    /// The page's view-space size (`PageSummary` width × height, not turned by the view).
    let pageSize: CGSize
    /// View rotation, quarter turns clockwise.
    let quarterTurns: Int
    /// Overlay points per page point.
    let scale: CGFloat

    @MainActor
    init(_ context: PageContext) {
        let tab = context.tab
        let page = tab.summary.pages.indices.contains(context.page) ? tab.summary.pages[context.page] : nil
        pageSize = CGSize(width: CGFloat(page?.width ?? 612), height: CGFloat(page?.height ?? 792))
        quarterTurns = ((tab.viewRotation % 4) + 4) % 4
        scale = context.scale
    }

    init(pageSize: CGSize, quarterTurns: Int, scale: CGFloat) {
        self.pageSize = pageSize
        self.quarterTurns = ((quarterTurns % 4) + 4) % 4
        self.scale = scale
    }

    /// A view-space point → overlay point.
    func toOverlay(_ p: CGPoint) -> CGPoint {
        let (w, h) = (pageSize.width, pageSize.height)
        let q: CGPoint
        switch quarterTurns {
        case 1: q = CGPoint(x: h - p.y, y: p.x)
        case 2: q = CGPoint(x: w - p.x, y: h - p.y)
        case 3: q = CGPoint(x: p.y, y: w - p.x)
        default: q = p
        }
        return CGPoint(x: q.x * scale, y: q.y * scale)
    }

    /// An overlay point → view-space point.
    func toView(_ o: CGPoint) -> CGPoint {
        let (w, h) = (pageSize.width, pageSize.height)
        let q = CGPoint(x: o.x / max(scale, 0.0001), y: o.y / max(scale, 0.0001))
        switch quarterTurns {
        case 1: return CGPoint(x: q.y, y: h - q.x)
        case 2: return CGPoint(x: w - q.x, y: h - q.y)
        case 3: return CGPoint(x: w - q.y, y: q.x)
        default: return q
        }
    }

    func toOverlay(_ r: FormViewRect) -> CGRect {
        let a = toOverlay(CGPoint(x: r.x, y: r.y))
        let b = toOverlay(CGPoint(x: r.x + r.width, y: r.y + r.height))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func toView(_ r: CGRect) -> FormViewRect {
        let a = toView(r.origin)
        let b = toView(CGPoint(x: r.maxX, y: r.maxY))
        return FormViewRect(x: Double(min(a.x, b.x)), y: Double(min(a.y, b.y)), width: Double(abs(a.x - b.x)), height: Double(abs(a.y - b.y)))
    }

    /// A screen-direction move (overlay points) as a view-space move in page points.
    func viewDelta(_ d: CGSize) -> CGSize {
        let a = toView(CGPoint.zero)
        let b = toView(CGPoint(x: d.width, y: d.height))
        return CGSize(width: b.x - a.x, height: b.y - a.y)
    }
}

/// The rect while a move or resize is in progress (upstream `prepare::dragged`). `corner`: which
/// corner moves (left?, top?). With `keepRatio` the field keeps its proportions.
enum FieldDrag: Equatable {
    case move
    case corner(left: Bool, top: Bool)

    func apply(to r: CGRect, delta d: CGSize, keepRatio: Bool) -> CGRect {
        switch self {
        case .move:
            return r.offsetBy(dx: d.width, dy: d.height)
        case .corner(let left, let top):
            var x0 = r.minX, y0 = r.minY, x1 = r.maxX, y1 = r.maxY
            if left { x0 += d.width } else { x1 += d.width }
            if top { y0 += d.height } else { y1 += d.height }
            if keepRatio, r.height > 0 {
                let ratio = r.width / r.height
                let w = abs(x1 - x0)
                let h = w / max(ratio, 0.0001)
                if top { y0 = y1 - h } else { y1 = y0 + h }
            }
            let out = CGRect(x: min(x0, x1), y: min(y0, y1), width: max(abs(x1 - x0), 1), height: max(abs(y1 - y0), 1))
            return out
        }
    }
}

/// The engine's view space (top-left origin, before the app's view rotation) for any page overlay,
/// so area overlays follow `DocumentTab.viewRotation` the way the page raster does (X01).
extension PageContext {
    var viewSpace: FormGeometry {
        FormGeometry(pageSize: unrotatedSize == .zero ? pointSize : unrotatedSize, quarterTurns: rotation, scale: scale)
    }

    /// The page view's size in overlay points (after the view rotation).
    var overlaySize: CGSize { CGSize(width: pointSize.width * scale, height: pointSize.height * scale) }

    /// A view-space point -> overlay point.
    func overlayPoint(_ p: CGPoint) -> CGPoint { viewSpace.toOverlay(p) }

    /// An overlay point -> view-space point.
    func viewSpacePoint(_ o: CGPoint) -> CGPoint { viewSpace.toView(o) }

    /// A view-space rectangle given by two corners -> the overlay rectangle it covers.
    func overlayRect(x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat) -> CGRect {
        let a = overlayPoint(CGPoint(x: x0, y: y0)), b = overlayPoint(CGPoint(x: x1, y: y1))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// An overlay rectangle -> the view-space rectangle [x0, y0, x1, y1] it covers.
    func viewSpaceRect(_ r: CGRect) -> [Double] {
        let a = viewSpacePoint(r.origin), b = viewSpacePoint(CGPoint(x: r.maxX, y: r.maxY))
        return [Double(min(a.x, b.x)), Double(min(a.y, b.y)), Double(max(a.x, b.x)), Double(max(a.y, b.y))]
    }
}
