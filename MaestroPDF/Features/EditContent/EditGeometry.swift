import CoreGraphics
import Foundation

/// Edit a PDF's page geometry, apart from the views so it can be tested: the view rotation, the
/// image rotate knob, and crop mode's grips (upstream `PageXform`, `turn_degrees_delta`,
/// `apply_crop`/`clamp_crop`).
///
/// The overlay works in *page space*: the page as the engine's view space draws it (top-left
/// origin, y down, after `/Rotate`), times the zoom. The view rotation turns that onto the screen.
enum EditGeometry {
    /// Quarter turns clockwise, 0–3.
    static func turns(_ rotation: Int) -> Int { ((rotation % 4) + 4) % 4 }

    /// Page space (`size`, unturned) → the turned page view (PageContext.toView's turn).
    static func transform(turns rotation: Int, size: CGSize) -> CGAffineTransform {
        let w = size.width, h = size.height
        switch turns(rotation) {
        case 1: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        case 2: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 3: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        default: return .identity
        }
    }

    /// A point on the turned page view → page space.
    static func toPage(_ p: CGPoint, turns rotation: Int, size: CGSize) -> CGPoint {
        p.applying(transform(turns: rotation, size: size).inverted())
    }

    /// A page-space box on the turned page view (its bounding box).
    static func toView(_ r: CGRect, turns rotation: Int, size: CGSize) -> CGRect {
        r.applying(transform(turns: rotation, size: size))
    }

    // MARK: Rotate knob

    /// Where the rotate knob sits and the edge point its stem starts from: above the middle of the
    /// top edge, or below the bottom edge when there's no room above (upstream `rotate_knob`).
    static func rotateKnob(_ r: CGRect) -> (knob: CGPoint, stem: CGPoint) {
        let above = CGPoint(x: r.midX, y: r.minY - 22)
        if above.y - 6 >= 0 { return (above, CGPoint(x: r.midX, y: r.minY)) }
        return (CGPoint(x: r.midX, y: r.maxY + 22), CGPoint(x: r.midX, y: r.maxY))
    }

    /// Degrees clockwise (-180…180) that turn from `start` onto `pointer` around `centre`; `snap`
    /// rounds to 15° steps (Shift). A pointer on the centre turns nothing.
    static func turnDegrees(centre: CGPoint, start: CGPoint, pointer: CGPoint, snap: Bool) -> Double {
        let a = CGPoint(x: start.x - centre.x, y: start.y - centre.y)
        let b = CGPoint(x: pointer.x - centre.x, y: pointer.y - centre.y)
        guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite, hypot(a.x, a.y) >= 4, hypot(b.x, b.y) >= 4 else { return 0 }
        // y points down: up is (0, -1), and clockwise is atan2(x, -y).
        let t0 = atan2(Double(a.x), Double(-a.y)) * 180 / .pi
        let t1 = atan2(Double(b.x), Double(-b.y)) * 180 / .pi
        var d = t1 - t0
        d = (d + 180).truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        d -= 180
        return snap ? (d / 15).rounded() * 15 : d
    }

    /// `p` turned `degrees` clockwise (on screen, y down) around `c`.
    static func turn(_ p: CGPoint, around c: CGPoint, degrees: Double) -> CGPoint {
        let (s, k) = (CGFloat(sin(degrees * .pi / 180)), CGFloat(cos(degrees * .pi / 180)))
        let v = CGPoint(x: p.x - c.x, y: p.y - c.y)
        return CGPoint(x: c.x + v.x * k - v.y * s, y: c.y + v.x * s + v.y * k)
    }

    /// `r`'s corners turned by `degrees` clockwise around its centre.
    static func turnedCorners(_ r: CGRect, degrees: Double) -> [CGPoint] {
        let c = CGPoint(x: r.midX, y: r.midY)
        return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map {
            turn($0, around: c, degrees: degrees)
        }
    }

    // MARK: Crop

    /// Crop mode's eight grips, clockwise from the top-left: which sides each moves (-1 the
    /// minimum side, 1 the maximum, 0 neither).
    static let cropGrips: [(x: Int, y: Int)] = [(-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0)]
    /// The grip index a press inside the box takes: the box moves.
    static let cropInside = 8

    static func cropGripPoints(_ r: CGRect) -> [CGPoint] {
        cropGrips.map { g in
            CGPoint(x: g.x < 0 ? r.minX : (g.x > 0 ? r.maxX : r.midX), y: g.y < 0 ? r.minY : (g.y > 0 ? r.maxY : r.midY))
        }
    }

    /// The box kept after dragging grip `grip` (or the inside) by `d` from `keep`, inside the
    /// picture's `frame`. A side keeps at least 5% of the picture (the engine's limit).
    static func cropDragged(keep: CGRect, frame: CGRect, grip: Int, d: CGSize) -> CGRect {
        guard d.width.isFinite, d.height.isFinite, !frame.isNull, frame.width > 0, frame.height > 0 else { return keep }
        if grip == cropInside {
            let dx = min(max(d.width, frame.minX - keep.minX), frame.maxX - keep.maxX)
            let dy = min(max(d.height, frame.minY - keep.minY), frame.maxY - keep.maxY)
            return keep.offsetBy(dx: dx, dy: dy)
        }
        guard cropGrips.indices.contains(grip) else { return keep }
        let g = cropGrips[grip]
        let minW = max(frame.width * 0.05, 1), minH = max(frame.height * 0.05, 1)
        var x0 = keep.minX, x1 = keep.maxX, y0 = keep.minY, y1 = keep.maxY
        if g.x < 0 { x0 = min(max(x0 + d.width, frame.minX), x1 - minW) }
        if g.x > 0 { x1 = max(min(x1 + d.width, frame.maxX), x0 + minW) }
        if g.y < 0 { y0 = min(max(y0 + d.height, frame.minY), y1 - minH) }
        if g.y > 0 { y1 = max(min(y1 + d.height, frame.maxY), y0 + minH) }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    static func same(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.01) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance && abs(a.maxX - b.maxX) < tolerance && abs(a.maxY - b.maxY) < tolerance
    }
}
