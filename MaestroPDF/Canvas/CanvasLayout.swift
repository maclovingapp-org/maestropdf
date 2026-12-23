import CoreGraphics

/// Where every page of a document sits on the canvas, computed exactly from the page sizes. The
/// canvas creates views only for the rows near the visible area, so a long document costs no more
/// than a short one, and a jump to any page lands exactly (no estimated heights).
struct CanvasLayout: Equatable {
    struct Row: Equatable {
        let pages: [Int]
        /// The row's box (its tallest page's height, its pages and gaps across).
        let frame: CGRect
        /// Each page's box, in content coordinates.
        let pageFrames: [CGRect]
    }

    let rows: [Row]
    let contentSize: CGSize

    /// - Parameters:
    ///   - rows: page indices per row (one page, or a two-up pair).
    ///   - pageSize: a page's displayed size in PDF points (after view rotation).
    ///   - leading, trailing: the space kept clear on each side (margin, floating panels, hotbar).
    ///   - viewport: the visible size; the content is at least this big, and rows centre in it.
    static func make(
        rows pageRows: [[Int]], pageSize: (Int) -> CGSize, zoom: CGFloat, gap: CGFloat, margin: CGFloat,
        leading: CGFloat, trailing: CGFloat, viewport: CGSize
    ) -> CanvasLayout {
        var sized: [(pages: [Int], sizes: [CGSize], width: CGFloat, height: CGFloat)] = []
        sized.reserveCapacity(pageRows.count)
        var widest: CGFloat = 0
        for row in pageRows {
            let sizes = row.map { page -> CGSize in
                let s = pageSize(page)
                return CGSize(width: max(s.width, 1) * zoom, height: max(s.height, 1) * zoom)
            }
            let width = sizes.reduce(0) { $0 + $1.width } + gap * CGFloat(max(sizes.count - 1, 0))
            let height = sizes.map(\.height).max() ?? 0
            widest = max(widest, width)
            sized.append((row, sizes, width, height))
        }
        let contentWidth = max(viewport.width, leading + widest + trailing)
        let lane = contentWidth - leading - trailing
        var y = margin
        var rows: [Row] = []
        rows.reserveCapacity(sized.count)
        for (i, row) in sized.enumerated() {
            let x = leading + max((lane - row.width) / 2, 0)
            var pageX = x
            let frames = row.sizes.map { size -> CGRect in
                // Pages centre vertically in their row, as an HStack does.
                let frame = CGRect(x: pageX, y: y + (row.height - size.height) / 2, width: size.width, height: size.height)
                pageX += size.width + gap
                return frame
            }
            rows.append(Row(pages: row.pages, frame: CGRect(x: x, y: y, width: row.width, height: row.height), pageFrames: frames))
            y += row.height + (i == sized.count - 1 ? 0 : gap)
        }
        let height = max(viewport.height, y + margin)
        return CanvasLayout(rows: rows, contentSize: CGSize(width: contentWidth, height: height))
    }

    /// The row showing `page`.
    func rowIndex(containing page: Int) -> Int? {
        rows.firstIndex { $0.pages.contains(page) }
    }

    /// The row at content height `y`: the last one starting at or above it (the first one above the
    /// first row, the last one below the end).
    func rowIndex(atY y: CGFloat) -> Int {
        guard !rows.isEmpty else { return 0 }
        var low = 0, high = rows.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if rows[mid].frame.minY <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The rows that touch `rect`, with `buffer` points extra above and below.
    func visibleRows(in rect: CGRect, buffer: CGFloat) -> Range<Int> {
        guard !rows.isEmpty else { return 0..<0 }
        let first = rowIndex(atY: rect.minY - buffer)
        var last = rowIndex(atY: rect.maxY + buffer)
        if rows[last].frame.minY > rect.maxY + buffer { last = max(last - 1, first) }
        return first..<(last + 1)
    }

    /// Where content height `y` falls: a row, and how far down it (beyond 1 in the gap below).
    func spot(atY y: CGFloat) -> (row: Int, fraction: CGFloat) {
        let index = rowIndex(atY: y)
        guard rows.indices.contains(index) else { return (0, 0) }
        let frame = rows[index].frame
        return (index, frame.height > 0 ? (y - frame.minY) / frame.height : 0)
    }

    /// The content height of `fraction` down row `row`.
    func y(row: Int, fraction: CGFloat) -> CGFloat {
        guard rows.indices.contains(row) else { return 0 }
        let frame = rows[row].frame
        return frame.minY + fraction * frame.height
    }

    /// The scroll origin that, after a zoom from `before` to `after`, keeps the content that was at
    /// `anchor` (viewport points) under the same viewport point. `origin` is the scroll origin
    /// before the zoom. Vertically the anchor keeps its place within its row; horizontally its
    /// place on the row, scaled by the zoom ratio, so margins and centring don't shift it.
    static func anchoredOrigin(before: CanvasLayout, after: CanvasLayout, origin: CGPoint, anchor: CGPoint,
                               ratio: CGFloat) -> CGPoint {
        let spot = before.spot(atY: origin.y + anchor.y)
        let y = after.y(row: spot.row, fraction: spot.fraction) - anchor.y
        let contentX = origin.x + anchor.x
        let x: CGFloat
        if before.rows.indices.contains(spot.row), after.rows.indices.contains(spot.row) {
            x = after.rows[spot.row].frame.minX + (contentX - before.rows[spot.row].frame.minX) * ratio - anchor.x
        } else {
            x = contentX / max(before.contentSize.width, 1) * after.contentSize.width - anchor.x
        }
        return CGPoint(x: x, y: y)
    }

    /// `origin` clamped so the viewport stays inside the content.
    func clamped(_ origin: CGPoint, viewport: CGSize) -> CGPoint {
        CGPoint(x: min(max(origin.x, 0), max(contentSize.width - viewport.width, 0)),
                y: min(max(origin.y, 0), max(contentSize.height - viewport.height, 0)))
    }
}
