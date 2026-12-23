import AppKit
import Observation
import SwiftUI

/// A text selection on one page (upstream `Selection`): a reading-order run between two glyphs,
/// or a column rectangle in page view space.
struct TextSelection: Equatable {
    enum Span: Equatable {
        case run(anchor: UInt32, head: UInt32)
        case column(CGRect)
    }

    let page: Int
    var span: Span
    /// Highlight rectangles (view space) and the copied text, from the engine.
    var rects: [CGRect] = []
    var text = ""
    var quads: [Double] = []
}

/// Find and Advanced Search state (upstream `Find`), shared by the find bar and the Search panel.
@MainActor
@Observable
final class FindState {
    var query = ""
    var caseSensitive = false
    var wholeWords = false
    /// Matches in document order.
    var matches: [FindHit] = []
    var current: Int?
    var searchedPages = 0
    /// Shown in the Search panel instead of the find bar.
    var inPanel = false
    var focusRequest = 0
    /// The query and options the matches are for.
    @ObservationIgnored var searchedKey = ""
    @ObservationIgnored var task: Task<Void, Never>?

    // Automatic following (upstream `Find::auto_from`, `auto_page`, `follow_ended`).
    /// The page the search started from while its match is picked automatically: a page that is
    /// searched later can still supply an earlier match, and the automatic choice follows it.
    var autoFrom: Int?
    /// The page the automatic choice last put the view on. Compared with the page shown, it
    /// tells an automatic scroll from one the reader made.
    var autoPage: Int?
    /// The reader ended automatic following (navigated, scrolled or picked a match).
    var followEnded = false

    var key: String { "\(caseSensitive)|\(wholeWords)|\(query)" }

    enum Follow: Equatable {
        /// The reader has not moved the view since the automatic choice: it follows `from`.
        case active(from: Int)
        /// The reader moved the view or picked a match: nothing may reveal a match on its own.
        case ended
        /// No automatic choice is being followed.
        case never
    }

    /// The first match at or after `page`, or the first match when none follows (the search
    /// wraps round the document).
    func firstAtOrAfter(_ page: Int) -> Int? {
        matches.firstIndex { Int($0.page) >= page } ?? (matches.isEmpty ? nil : 0)
    }

    /// How a page searched now relates to the automatic choice, with `viewed` the page shown.
    func followPage(viewed: Int) -> Follow {
        if followEnded { return .ended }
        switch (autoFrom, autoPage) {
        case let (from?, page?) where page == viewed: return .active(from: from)
        case (nil, nil): return .never
        default:
            stopFollowing()
            return .ended
        }
    }

    /// Start following for a new search from `viewed`: refining the query keeps the page the
    /// reader started from while the view is still where the automatic choice put it.
    func beginFollowing(viewed: Int) -> Int {
        let from: Int
        if let f = autoFrom, let p = autoPage, !followEnded, p == viewed { from = f } else { from = viewed }
        autoFrom = from
        autoPage = viewed
        followEnded = false
        return from
    }

    /// The selected match is now the reader's choice to keep.
    func stopFollowing() {
        autoFrom = nil
        autoPage = nil
        followEnded = true
    }

    /// Merge the matches of one searched page and choose the current match as the upstream app's
    /// `refresh_find_page` does. Returns the match to reveal (scroll to), if any.
    func merge(_ hits: [FindHit], page: Int, viewed: Int) -> FindHit? {
        let previous = current.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        let follow = followPage(viewed: viewed)
        matches.removeAll { Int($0.page) == page }
        let insertAt = matches.firstIndex { Int($0.page) > page } ?? matches.count
        matches.insert(contentsOf: hits, at: insertAt)
        if case let .active(from) = follow {
            current = firstAtOrAfter(from)
            let selected = current.map { matches[$0] }
            if let selected, !Self.same(selected, previous) {
                autoPage = Int(selected.page)
                return selected
            }
            return nil
        }
        // A match the reader picked keeps its identity; otherwise the first match at or after the
        // page shown is selected for the panel, and the view stays put.
        let preserved = previous.flatMap { p in matches.firstIndex { Self.same($0, p) } }
        current = preserved ?? firstAtOrAfter(viewed)
        return nil
    }

    static func same(_ a: FindHit?, _ b: FindHit?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.page == b.page && a.start == b.start && a.end == b.end
    }
}

/// The per-document reading state this area keeps beside `DocumentTab`.
@MainActor
@Observable
final class ReadingState {
    let tabID: UInt64

    // Text selection
    var selection: TextSelection?
    /// Select All while scrolling continuously: the whole document's text.
    var allText = false
    /// The selection whose floating actions were dismissed (Copy keeps the words selected).
    var actionsDismissed: TextSelection?

    // Find
    var find: FindState?

    // Pages panel
    var thumbnailZoom: Double = 1
    var selectAnchor: Int?
    /// The Pages panel has keyboard focus (⌘A then selects every page).
    @ObservationIgnored var pagesFocused = false

    /// Select every page without navigating (upstream `select_all_pages`).
    func selectAllPages(_ tab: DocumentTab) -> Bool {
        tab.selectedPages = Set(0..<tab.pageCount)
        selectAnchor = tab.pageCount > 0 ? tab.currentPage : nil
        return !tab.selectedPages.isEmpty
    }

    // Bookmarks panel
    var bookmarkQuery = ""
    var bookmarkOpen: [[UInt32]: Bool] = [:]
    var renaming: [UInt32]?
    var renameText = ""

    // Canvas
    /// The visible size of the document area, for Marquee Zoom.
    var viewport: CGSize = .zero
    /// Each laid-out page in window coordinates, so the reader's place (the page and point at the
    /// top of the document area) can be found without the scroll offset.
    @ObservationIgnored var pageFrames: [Int: CGRect] = [:]
    /// The document area's top-left as far as pages go (past the floating panels), and the size
    /// pages are seen in, both in window coordinates.
    @ObservationIgnored var readingCorner: CGPoint = .zero
    @ObservationIgnored var readingArea: CGSize = .zero
    /// Where the pointer last was over a page (page view space), for the page menu's items.
    @ObservationIgnored var pointer: (page: Int, at: CGPoint)?
    /// Page text outlines and links, for the cursor and hit areas; dropped on every edit.
    @ObservationIgnored var layouts: [Int: PageTextLayout] = [:]
    @ObservationIgnored var links: [Int: [PageLink]] = [:]
    @ObservationIgnored var annotationRects: [Int: [CGRect]] = [:]
    @ObservationIgnored var cachedRevision = -1
    /// Bumped when the outline, layers or attachments may have changed.
    var listsRevision = 0

    init(tabID: UInt64) { self.tabID = tabID }

    /// Where a new bookmark goes (upstream `bookmark_position`): the selection's top-left corner as
    /// the screen shows it, else the page at the top edge of the document area (`top`, window
    /// coordinates) — one that crosses it, else the nearest one below — at that height. Points
    /// are in page view space; a coordinate left out keeps the reader's place along that axis.
    func bookmarkPosition(top: CGFloat, tab: DocumentTab) -> (page: Int, x: CGFloat?, y: CGFloat?)? {
        if let s = selection, !s.rects.isEmpty {
            let b = s.rects.dropFirst().reduce(s.rects[0]) { $0.union($1) }
            // View rotation turns the page on screen, so the corner at the top-left differs.
            let corner: CGPoint = switch ((tab.viewRotation % 4) + 4) % 4 {
            case 1: CGPoint(x: b.minX, y: b.maxY)
            case 2: CGPoint(x: b.maxX, y: b.maxY)
            case 3: CGPoint(x: b.maxX, y: b.minY)
            default: CGPoint(x: b.minX, y: b.minY)
            }
            return (s.page, corner.x, corner.y)
        }
        let shown = pageFrames.filter { $0.value.width > 0 && $0.value.height > 0 }
        // A page showing less than a pixel at the top is rounding, unless nothing else shows.
        func pick(_ slack: CGFloat) -> (key: Int, value: CGRect)? {
            let showing = shown.filter { $0.value.maxY > top + slack }
            if let crossing = showing.filter({ $0.value.minY <= top }).min(by: { $0.key < $1.key }) { return crossing }
            return showing.min { ($0.value.minY, $0.key) < ($1.value.minY, $1.key) }
        }
        guard let (page, frame) = pick(1) ?? pick(0) else { return nil }
        let scale = frame.width / max(tab.pageSize(page).width, 1)
        // Above the page (in the gap before it) is the page's own top.
        let local = CGPoint(x: frame.width / 2, y: max(top, frame.minY) - frame.minY)
        let p = PageMapper(tab: tab, page: page, scale: scale).toPage(local)
        let size = PageMapper(tab: tab, page: page, scale: 1).size
        // The window's vertical is the view's y, or its x when the view is turned a quarter.
        if tab.viewRotation % 2 == 0 { return (page, nil, min(max(p.y, 0), size.height)) }
        return (page, min(max(p.x, 0), size.width), nil)
    }

    func clearSelection() {
        selection = nil
        allText = false
        actionsDismissed = nil
    }

    /// Drop per-page caches after the document changed.
    func sync(revision: Int) {
        guard revision != cachedRevision else { return }
        cachedRevision = revision
        layouts.removeAll()
        links.removeAll()
        annotationRects.removeAll()
        listsRevision += 1
    }
}

/// The reading states of the open documents.
@MainActor
enum ReadingStore {
    private static var states: [UInt64: ReadingState] = [:]

    static func state(for tab: DocumentTab) -> ReadingState {
        if let s = states[tab.id] { return s }
        let s = ReadingState(tabID: tab.id)
        states[tab.id] = s
        return s
    }

    static func existing(_ id: UInt64) -> ReadingState? { states[id] }

    /// Drop a closed document's state (its search stops).
    static func forget(_ id: UInt64) {
        states[id]?.find?.task?.cancel()
        states[id] = nil
    }

    /// Forget documents that are no longer open.
    static func prune(open ids: [UInt64]) {
        let keep = Set(ids)
        for id in states.keys where !keep.contains(id) { states[id] = nil }
    }
}

extension Palette {
    /// Text selected on a page: a flat blue, light enough to read through.
    static let textSelection = marker.opacity(0.28)
    /// The current search match and the other matches.
    static let currentSearchHit = Color(nsColor: .findHighlightColor).opacity(0.75)
    static let otherSearchHit = Color(nsColor: .findHighlightColor).opacity(0.35)
    /// The marquee and snapshot rectangle.
    static let marquee = Palette.marker
}

/// Maps page view space (points, y down, after `/Rotate`) to a page overlay and back, applying
/// the tab's view rotation.
struct PageMapper {
    /// The page's size in view space before view rotation.
    let size: CGSize
    let quarterTurns: Int
    let scale: CGFloat

    @MainActor init(tab: DocumentTab, page: Int, scale: CGFloat) {
        if tab.summary.pages.indices.contains(page) {
            let p = tab.summary.pages[page]
            size = CGSize(width: CGFloat(p.width), height: CGFloat(p.height))
        } else {
            size = CGSize(width: 612, height: 792)
        }
        quarterTurns = ((tab.viewRotation % 4) + 4) % 4
        self.scale = scale
    }

    func toView(_ p: CGPoint) -> CGPoint {
        let (w, h) = (size.width, size.height)
        let r: CGPoint
        switch quarterTurns {
        case 1: r = CGPoint(x: h - p.y, y: p.x)
        case 2: r = CGPoint(x: w - p.x, y: h - p.y)
        case 3: r = CGPoint(x: p.y, y: w - p.x)
        default: r = p
        }
        return CGPoint(x: r.x * scale, y: r.y * scale)
    }

    func toPage(_ v: CGPoint) -> CGPoint {
        let (w, h) = (size.width, size.height)
        let p = CGPoint(x: v.x / max(scale, 0.0001), y: v.y / max(scale, 0.0001))
        switch quarterTurns {
        case 1: return CGPoint(x: p.y, y: h - p.x)
        case 2: return CGPoint(x: w - p.x, y: h - p.y)
        case 3: return CGPoint(x: w - p.y, y: p.x)
        default: return p
        }
    }

    func toView(_ r: NavViewRect) -> CGRect {
        let a = toView(CGPoint(x: CGFloat(r.x0), y: CGFloat(r.y0)))
        let b = toView(CGPoint(x: CGFloat(r.x1), y: CGFloat(r.y1)))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func toPage(rect r: CGRect) -> NavViewRect {
        let a = toPage(r.origin), b = toPage(CGPoint(x: r.maxX, y: r.maxY))
        return NavViewRect(x0: Float(min(a.x, b.x)), y0: Float(min(a.y, b.y)), x1: Float(max(a.x, b.x)), y1: Float(max(a.y, b.y)))
    }
}

/// Page sizes in the unit the region measures in (upstream `Unit::system`).
enum PageSizeFormat {
    static func text(width: Float, height: Float, locale: Locale = .current) -> String {
        let inches = locale.measurementSystem == .us || ["US", "LR", "MM"].contains(locale.region?.identifier ?? "")
        if inches {
            return String(format: "%.2f × %.2f in", Double(width) / 72, Double(height) / 72)
        }
        return String(format: "%.1f × %.1f mm", Double(width) * 25.4 / 72, Double(height) * 25.4 / 72)
    }
}

/// Byte sizes as upstream shows them ("12.3 KB").
enum ByteSize {
    static func text(_ n: UInt64) -> String {
        if n >= 1 << 20 { return String(format: "%.1f MB", Double(n) / Double(1 << 20)) }
        if n >= 1 << 10 { return String(format: "%.1f KB", Double(n) / Double(1 << 10)) }
        return n == 1 ? String(localized: "1 byte") : String(localized: "\(n) bytes")
    }
}
