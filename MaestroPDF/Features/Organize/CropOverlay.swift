import AppKit
import SwiftUI

/// The Crop tool on a page (upstream `canvas/crop.rs`): drag a rectangle to crop the page to it,
/// dimming what will be cut away; double-click the page for Set Page Boxes.
struct CropOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var start: CGPoint?
    @State private var end: CGPoint?

    var body: some View {
        if model.quickTool == .crop {
            let allowed = model.isEnabled("page.crop")
            let size = CGSize(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                if let rect = dragRect(size: size) {
                    Path { p in
                        p.addRect(CGRect(origin: .zero, size: size))
                        p.addRect(rect)
                    }
                    .fill(Palette.scrim(0.27), style: FillStyle(eoFill: true))
                    Rectangle().stroke(Palette.marker, lineWidth: 1)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            .frame(width: size.width, height: size.height)
            .onContinuousHover { phase in
                switch phase {
                case .active: (allowed ? NSCursor.crosshair : NSCursor.operationNotAllowed).set()
                case .ended: NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard allowed else { return }
                        if start == nil { start = value.startLocation }
                        end = value.location
                    }
                    .onEnded { _ in finish(size: size) },
                including: allowed ? .all : .none
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                guard allowed else { return }
                context.tab.go(to: context.page)
                Organize.openBoxes(model)
            })
            .accessibilityLabel(Text("Crop page \(context.tab.pageLabel(context.page))"))
        }
    }

    private func dragRect(size: CGSize) -> CGRect? {
        guard let start, let end else { return nil }
        let clamp: (CGPoint) -> CGPoint = { CGPoint(x: min(max($0.x, 0), size.width), y: min(max($0.y, 0), size.height)) }
        let a = clamp(start), b = clamp(end)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func finish(size: CGSize) {
        defer { start = nil; end = nil }
        guard let rect = dragRect(size: size), rect.width >= 4, rect.height >= 4 else { return }
        let tab = context.tab
        // View points → page view points (y down, after the page's own rotation), undoing the
        // view rotation, which only turns the display.
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)].map { unrotate($0, tab: tab) }
        let x0 = Float(min(corners[0].x, corners[1].x)), x1 = Float(max(corners[0].x, corners[1].x))
        let y0 = Float(min(corners[0].y, corners[1].y)), y1 = Float(max(corners[0].y, corners[1].y))
        Organize.apply(model, tab) {
            try model.engine.cropPageToViewRect(document: tab.id, page: UInt32(context.page), rect: [x0, y0, x1, y1])
        }
    }

    private func unrotate(_ p: CGPoint, tab: DocumentTab) -> CGPoint {
        let x = p.x / context.scale, y = p.y / context.scale
        let page = OrganizeCell.pageSize(tab, context.page)
        let (w, h) = (page.width, page.height)
        switch ((tab.viewRotation % 4) + 4) % 4 {
        case 1: return CGPoint(x: y, y: h - x)
        case 2: return CGPoint(x: w - x, y: h - y)
        case 3: return CGPoint(x: w - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }
}
