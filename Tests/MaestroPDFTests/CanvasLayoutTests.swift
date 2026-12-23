import CoreGraphics
import Testing
@testable import MaestroPDF

struct CanvasLayoutTests {
    private func layout(count: Int = 1300, zoom: CGFloat = 1, twoUp: Bool = false) -> CanvasLayout {
        let rows: [[Int]] = twoUp ? stride(from: 0, to: count, by: 2).map { Array($0..<min($0 + 2, count)) } : (0..<count).map { [$0] }
        return CanvasLayout.make(rows: rows, pageSize: { $0 % 7 == 0 ? CGSize(width: 792, height: 612) : CGSize(width: 612, height: 792) },
                                 zoom: zoom, gap: 12, margin: 24, leading: 40, trailing: 30, viewport: CGSize(width: 1000, height: 700))
    }

    /// Rows stack exactly: each starts one gap below the last, and the content ends one margin below.
    @Test func rowsStackExactly() {
        let l = layout()
        for i in 1..<l.rows.count {
            #expect(abs(l.rows[i].frame.minY - (l.rows[i - 1].frame.maxY + 12)) < 0.001)
        }
        #expect(abs(l.contentSize.height - (l.rows.last!.frame.maxY + 24)) < 0.001)
    }

    @Test func lookupsMatchTheFrames() {
        let l = layout(zoom: 1.5)
        for row in [0, 1, 650, 1299] {
            let frame = l.rows[row].frame
            #expect(l.rowIndex(atY: frame.minY) == row)
            #expect(l.rowIndex(atY: frame.midY) == row)
            let spot = l.spot(atY: frame.minY + frame.height * 0.3)
            #expect(spot.row == row && abs(spot.fraction - 0.3) < 0.0001)
            #expect(abs(l.y(row: row, fraction: 0.3) - (frame.minY + frame.height * 0.3)) < 0.0001)
        }
        #expect(l.rowIndex(containing: 777) == 777)
    }

    /// Only the rows near the visible rectangle are created.
    @Test func visibleRowsCoverTheViewAndNoMore() {
        let l = layout()
        let rect = CGRect(x: 0, y: l.rows[500].frame.minY + 100, width: 1000, height: 700)
        let rows = l.visibleRows(in: rect, buffer: 0)
        #expect(rows.contains(500) && rows.count <= 3)
        #expect(l.visibleRows(in: rect, buffer: 700).count < 8)
    }

    /// Two-up rows centre their pair, and pages centre vertically in the row.
    @Test func twoUpRowsCentre() {
        let l = layout(count: 9, twoUp: true)
        let row = l.rows[0]
        #expect(row.pageFrames.count == 2)
        #expect(abs(row.pageFrames[0].maxX + 12 - row.pageFrames[1].minX) < 0.001)
        let landscape = row.pageFrames[0]
        #expect(abs(landscape.midY - row.frame.midY) < 0.001)
    }

    /// A zoom keeps the same spot findable: the fraction down a row is the same at both zooms.
    @Test func spotsSurviveZoom() {
        let a = layout(zoom: 1), b = layout(zoom: 2.5)
        let y = a.y(row: 321, fraction: 0.42)
        let spot = a.spot(atY: y)
        #expect(spot.row == 321)
        #expect(b.spot(atY: b.y(row: spot.row, fraction: spot.fraction)).row == 321)
    }

    /// Zooming in and out around a point (pinch or the zoom keys) keeps the same spot of the same
    /// page under it, step after step, with no drift (the canvas used to wander off the page).
    @Test func zoomKeepsTheAnchoredSpotStill() {
        let viewport = CGSize(width: 1000, height: 700)
        let anchor = CGPoint(x: 420, y: 310)
        // The page point under the anchor, in PDF points.
        func pagePoint(_ l: CanvasLayout, _ zoom: CGFloat, _ origin: CGPoint) -> (page: Int, x: CGFloat, y: CGFloat) {
            let content = CGPoint(x: origin.x + anchor.x, y: origin.y + anchor.y)
            let row = l.rows[l.rowIndex(atY: content.y)]
            let frame = row.pageFrames[0]
            return (row.pages[0], (content.x - frame.minX) / zoom, (content.y - frame.minY) / zoom)
        }
        var zoom: CGFloat = 1
        var l = layout(count: 13, zoom: zoom)
        // Start with the anchor in the middle of page 6.
        var origin = l.clamped(CGPoint(x: 0, y: l.rows[6].frame.midY - anchor.y), viewport: viewport)
        var previous = pagePoint(l, zoom, origin)
        for next: CGFloat in [1.37, 2.4, 0.57, 1.89, 0.48, 3.1, 1.0, 1.29, 0.33, 1.0] {
            let after = layout(count: 13, zoom: next)
            let scrollsX = l.contentSize.width > viewport.width + 1 && after.contentSize.width > viewport.width + 1
            origin = after.clamped(CanvasLayout.anchoredOrigin(before: l, after: after, origin: origin, anchor: anchor, ratio: next / zoom),
                                   viewport: viewport)
            zoom = next
            l = after
            let now = pagePoint(l, zoom, origin)
            #expect(now.page == previous.page, "zoom \(next)")
            #expect(abs(now.y - previous.y) < 0.5, "zoom \(next): y \(now.y) vs \(previous.y)")
            // A page narrower than the view stays centred, so only a view that scrolls sideways
            // before and after can keep the horizontal spot.
            if scrollsX { #expect(abs(now.x - previous.x) < 0.5, "zoom \(next): x \(now.x) vs \(previous.x)") }
            previous = now
        }
    }
}
