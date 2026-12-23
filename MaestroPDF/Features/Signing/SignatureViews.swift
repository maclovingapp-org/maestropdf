import AppKit
import SwiftUI

/// Engine calls that need no open document (script outlines, image import, digital IDs).
@MainActor
enum SigningEngine {
    static let shared = Engine()
    private static var outlines: [String: ScriptOutlineInfo] = [:]

    static func outline(_ text: String) -> ScriptOutlineInfo {
        if let cached = outlines[text] { return cached }
        let o = shared.fillScriptOutline(text: text)
        if outlines.count > 64 { outlines.removeAll() }
        outlines[text] = o
        return o
    }
}

/// Text in the script font, fitted into the shape's rectangle and centred (non-zero winding),
/// as upstream `script_preview` draws it: at most 90 % of the height and 95 % of the width.
struct ScriptTextShape: Shape {
    let outline: ScriptOutlineInfo

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let span = max(outline.top - outline.bottom, 0.1)
        let width = max(outline.right - outline.left, 0.01)
        guard !outline.contours.isEmpty, rect.width > 0, rect.height > 0 else { return path }
        let k = min(Double(rect.height) * 0.9 / span, Double(rect.width) * 0.95 / width)
        let x0 = Double(rect.minX) + (Double(rect.width) - width * k) / 2
        let midY = Double(rect.midY)
        for contour in outline.contours {
            var first = true
            var i = 0
            while i + 1 < contour.count {
                let p = CGPoint(x: x0 + (contour[i] - outline.left) * k, y: midY + (outline.top + outline.bottom) / 2 * k - contour[i + 1] * k)
                if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                i += 2
            }
            path.closeSubpath()
        }
        return path
    }
}

/// Drawn strokes (y up) fitted into the rectangle, centred.
struct StrokesShape: Shape {
    let strokes: [[CGPoint]]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let points = strokes.flatMap { $0 }.filter { $0.x.isFinite && $0.y.isFinite }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(), let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return path }
        let scale = min(rect.width / max(maxX - minX, 0.01), rect.height / max(maxY - minY, 0.01))
        let cx = (minX + maxX) / 2, cy = (minY + maxY) / 2
        for stroke in strokes {
            let pts = stroke.map { CGPoint(x: rect.midX + ($0.x - cx) * scale, y: rect.midY + (cy - $0.y) * scale) }
            guard let first = pts.first else { continue }
            path.move(to: first)
            pts.dropFirst().forEach { path.addLine(to: $0) }
        }
        return path
    }
}

/// A saved signature drawn as large as fits, centred (upstream `paint_saved`). Always black
/// ink: the surface behind it is white in every theme, like the page.
struct SavedSignatureView: View {
    let saved: SavedSignature
    var lineWidth: CGFloat = 1.5

    var body: some View {
        switch saved {
        case .typed(let text):
            ScriptTextShape(outline: SigningEngine.outline(text)).fill(Color.black, style: FillStyle(eoFill: false))
        case .drawn(let strokes):
            StrokesShape(strokes: strokes).stroke(Color.black, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .image(let png, _, _):
            SignatureImageView(png: png)
        }
    }
}

struct SignatureImageView: View {
    let png: Data
    var body: some View {
        if let image = NSImage(data: png) {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        }
    }
}

/// A white card with a hairline border: the surface signatures are drawn and previewed on.
struct SignatureSurface<Content: View>: View {
    var height: CGFloat = 150
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.separator))
    }
}
