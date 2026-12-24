import AppKit
import Foundation
import Observation

/// How pages are laid out (upstream `PageLayout`).
enum PageLayout: String, CaseIterable, Identifiable, Codable, Sendable {
    case single, continuous, twoUp, twoUpContinuous
    var id: String { rawValue }

    var title: String {
        switch self {
        case .single: String(localized: "Single Page")
        case .continuous: String(localized: "Single Page Continuous")
        case .twoUp: String(localized: "Two Pages")
        case .twoUpContinuous: String(localized: "Two Pages Continuous")
        }
    }

    var symbol: String {
        switch self {
        case .single: "doc"
        case .continuous: "rectangle.split.1x2"
        case .twoUp: "book"
        case .twoUpContinuous: "rectangle.split.2x2"
        }
    }

    var isTwoUp: Bool { self == .twoUp || self == .twoUpContinuous }
    var isContinuous: Bool { self == .continuous || self == .twoUpContinuous }
}

enum ZoomFit: String, Codable, Sendable {
    case none, width, page, visible
}

/// One open document and its view state.
@MainActor
@Observable
final class DocumentTab: Identifiable {
    let id: UInt64
    var summary: DocumentSummary
    var url: URL?

    // View
    var zoom: Double = 1.0
    /// The zoom in effect after resolving the fit mode (what the zoom field shows).
    var displayedZoom: Double = 1.0
    var fit: ZoomFit = .width
    var layout: PageLayout = .continuous
    var showGaps = true
    var coverPage = false
    /// View rotation in quarter turns clockwise (does not change the document).
    var viewRotation = 0
    var currentPage = 0
    /// Pages selected in the thumbnails or organize grid.
    var selectedPages: Set<Int> = []
    var fieldHighlights = AppModel.storage.object(forKey: "highlight_fields") as? Bool ?? true
    var noticeDismissed = false
    /// Bumped whenever the document's pixels change (edit, undo, redo), to drop cached rasters.
    var revision = 0
    /// Ask the canvas to scroll a page into view with `fraction` (0 top … 1 bottom) of the page at the
    /// same fraction of the viewport. Bookmarks, search results and marquee zoom use it.
    var scrollRequest: ScrollRequest?

    struct ScrollRequest: Equatable {
        var page: Int
        var fraction: CGFloat = 0
        /// Distinguishes repeated requests for the same place.
        var serial = UUID()
    }

    /// Scroll so that PDF point `y` (from the page top, in points) of `page` is near the viewport top.
    func scroll(toPage page: Int, yFromTop: CGFloat = 0) {
        let height = max(pageSize(page).height, 1)
        go(to: page)
        scrollRequest = ScrollRequest(page: page, fraction: min(max(yFromTop / height, 0), 1))
    }

    /// Back/forward view history (page indices).
    var history: [Int] = []
    var historyIndex = -1

    let renderer: PageRenderer

    init(summary: DocumentSummary, url: URL?, engine: Engine) {
        id = summary.id
        self.summary = summary
        self.url = url
        renderer = PageRenderer(engine: engine, document: summary.id)
    }

    var title: String { summary.name }
    var pageCount: Int { summary.pages.count }
    var isDirty: Bool { summary.dirty }

    /// What each edit since the last save was (its undo label, oldest first), for the save toast.
    var changesSinceSave: [String] = []
    /// When the last edit landed, so a toast that follows straight after can offer Undo.
    @ObservationIgnored var lastEditAt = Date.distantPast

    /// Replace the summary after an edit and drop stale rasters.
    func update(_ new: DocumentSummary, pixelsChanged: Bool = true) {
        let oldDepth = summary.undoDepth
        summary = new
        if new.undoDepth > oldDepth {
            changesSinceSave.append(new.undoLabel ?? "")
            lastEditAt = Date()
        } else if new.undoDepth < oldDepth {
            changesSinceSave.removeLast(min(changesSinceSave.count, Int(oldDepth - new.undoDepth)))
        }
        if !new.dirty { changesSinceSave = [] }
        if pixelsChanged {
            revision += 1
            renderer.invalidate()
        }
        currentPage = min(currentPage, max(0, pageCount - 1))
    }

    func pageSize(_ index: Int) -> CGSize {
        guard summary.pages.indices.contains(index) else { return CGSize(width: 612, height: 792) }
        let page = summary.pages[index]
        let rotated = viewRotation % 2 != 0
        return rotated ? CGSize(width: CGFloat(page.height), height: CGFloat(page.width)) : CGSize(width: CGFloat(page.width), height: CGFloat(page.height))
    }

    func pageLabel(_ index: Int) -> String {
        guard summary.pages.indices.contains(index) else { return "\(index + 1)" }
        return summary.pages[index].label
    }

    func stepHistory(forward: Bool) {
        if forward {
            guard historyIndex + 1 < history.count else { return }
            historyIndex += 1
        } else {
            guard historyIndex >= 0, history.indices.contains(historyIndex) else { return }
            if historyIndex == history.count - 1, history.last != currentPage { history.append(currentPage) }
            historyIndex -= 1
        }
        let index = min(max(historyIndex + (forward ? 0 : 1), 0), history.count - 1)
        if history.indices.contains(index) { currentPage = history[index] }
    }

    var canGoBack: Bool { historyIndex >= 0 }
    var canGoForward: Bool { historyIndex + 1 < history.count - 1 }

    func go(to page: Int, recordHistory: Bool = true) {
        let target = min(max(page, 0), max(0, pageCount - 1))
        if recordHistory, target != currentPage {
            history = Array(history.prefix(historyIndex + 1)) + [currentPage]
            historyIndex = history.count - 1
        }
        currentPage = target
    }
}

/// Collects rasters from the engine's render pool for one document and keeps a small cache.
@MainActor
@Observable
final class PageRenderer {
    @ObservationIgnored private let engine: Engine
    @ObservationIgnored private let document: UInt64
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var pending: Set<String> = []

    /// Page images keyed by page and scale bucket, with each page's keys and the total size kept
    /// alongside: the organize grid holds a thousand, and searching all of them for every
    /// thumbnail drawn or received kept the main thread busy.
    struct ImageCache {
        private(set) var byKey: [String: CGImage] = [:]
        private var keysOfPage: [Int: Set<String>] = [:]
        private(set) var bytes = 0

        subscript(key: String) -> CGImage? { byKey[key] }

        mutating func insert(_ image: CGImage, key: String, page: Int) {
            remove(key, page: page)
            byKey[key] = image
            keysOfPage[page, default: []].insert(key)
            bytes += image.bytesPerRow * image.height
        }

        mutating func remove(_ key: String, page: Int) {
            guard let old = byKey.removeValue(forKey: key) else { return }
            bytes -= old.bytesPerRow * old.height
            keysOfPage[page]?.remove(key)
            if keysOfPage[page]?.isEmpty == true { keysOfPage[page] = nil }
        }

        mutating func remove(page: Int) {
            for key in keysOfPage[page] ?? [] { remove(key, page: page) }
        }

        /// The widest image of a page.
        func widest(page: Int) -> CGImage? {
            keysOfPage[page]?.compactMap { byKey[$0] }.max { $0.width < $1.width }
        }
    }

    /// Cached page images.
    private(set) var images = ImageCache()
    /// Increments when a new image arrives, so views redraw.
    private(set) var generation = 0

    init(engine: Engine, document: UInt64) {
        self.engine = engine
        self.document = document
        MemoryPressure.shared.watch(self)
    }

    static func key(page: Int, scale: Float) -> String { "\(page)@\(Int((scale * 100).rounded()))" }

    /// The whole-page picture's scale: the wanted one, capped so a page stays under 8 million
    /// pixels (sharper detail comes from tiles). Bucketed like the wanted scale.
    nonisolated static func baseScale(for pageSize: CGSize, wanted: Float) -> Float {
        let area = max(Float(pageSize.width * pageSize.height), 1)
        let cap = (8_000_000 / area).squareRoot()
        // Past the cap, tiles carry the detail and the whole-page picture is only a placeholder.
        let scale = wanted > cap ? min((2_000_000 / area).squareRoot(), 16) : min(wanted, 16)
        return max((scale * 8).rounded(.down) / 8, 0.25)
    }

    // MARK: Tiles (sharp detail where a whole-page picture would be too big)

    /// Tile side in device pixels.
    nonisolated static let tileSize = 512

    /// A rendered part of a page: its rectangle in device pixels at `scale`, in the page's own
    /// (unrotated) orientation.
    struct TileImage {
        let page: Int
        let scale: Float
        let rect: CGRect
        let image: CGImage
    }

    static func tileKey(page: Int, scale: Float, x: Int, y: Int) -> String {
        "\(key(page: page, scale: scale))#\(x),\(y)"
    }

    /// Cached tiles, any scale (older scales stay as placeholders while sharper ones render).
    private(set) var tiles: [String: TileImage] = [:]
    /// The order tiles arrived in, oldest first, for trimming.
    @ObservationIgnored private var tileOrder: [String] = []

    /// A page's cached tiles, coarsest first (so sharper ones draw on top).
    func tiles(page: Int) -> [TileImage] {
        tiles.values.filter { $0.page == page }.sorted { $0.scale < $1.scale }
    }

    /// Ask for these tiles of `page` at `scale` (tile column and row in a `tileSize` grid,
    /// clipped to `pixelSize`, the page's size in device pixels).
    func requestTiles(_ cells: [(page: Int, column: Int, row: Int, pixelSize: CGSize)], scale: Float) {
        let size = Self.tileSize
        wants["tiles"] = cells.compactMap { cell in
            let x = cell.column * size, y = cell.row * size
            let w = min(size, Int(cell.pixelSize.width.rounded(.up)) - x)
            let h = min(size, Int(cell.pixelSize.height.rounded(.up)) - y)
            guard w > 0, h > 0, tiles[Self.tileKey(page: cell.page, scale: scale, x: x, y: y)] == nil else { return nil }
            return RenderJob(page: UInt32(cell.page), scale: scale, tileX: UInt32(x), tileY: UInt32(y),
                             tileWidth: UInt32(w), tileHeight: UInt32(h), tag: UInt64(cell.page), preview: false)
        }
        submit()
    }

    /// Keep the newest `limit` tiles at `scale` and at most `others` from other scales.
    func trimTiles(keeping scale: Float, limit: Int = 48, others: Int = 16) {
        let current = Self.key(page: 0, scale: scale).split(separator: "@").last.map(String.init) ?? ""
        var keptCurrent = 0, keptOthers = 0
        var keep = Set<String>()
        for key in tileOrder.reversed() {
            guard tiles[key] != nil else { continue }
            let isCurrent = key.split(separator: "@").last?.hasPrefix(current + "#") == true
            if isCurrent, keptCurrent < limit { keptCurrent += 1; keep.insert(key) }
            else if !isCurrent, keptOthers < others { keptOthers += 1; keep.insert(key) }
        }
        for key in tiles.keys where !keep.contains(key) { tiles[key] = nil }
        tileOrder = tileOrder.filter { keep.contains($0) }
    }

    /// Under memory pressure: keep only what the canvas needs right now.
    func relieve(critical: Bool) {
        trim(around: lastPage, limit: critical ? 4 : 10)
        stale = ImageCache()
        if let scale = tiles.values.map(\.scale).max() { trimTiles(keeping: scale, limit: critical ? 24 : 40, others: 0) }
    }

    @ObservationIgnored private var lastPage = 0

    private static func jobKey(_ job: RenderJob) -> String {
        if let x = job.tileX, let y = job.tileY { return tileKey(page: Int(job.page), scale: job.scale, x: Int(x), y: Int(y)) }
        return key(page: Int(job.page), scale: job.scale)
    }

    func image(page: Int, scale: Float) -> CGImage? { images[Self.key(page: page, scale: scale)] }

    /// The sharpest cached image for a page at any scale (a placeholder while the exact one renders).
    func anyImage(page: Int) -> CGImage? {
        images.widest(page: page) ?? stale.widest(page: page)
    }

    /// The scale of the quick, small picture a page shows until its sharp one is ready.
    nonisolated static let quickScale: Float = 0.5

    /// What each client (canvas, thumbnails, organize grid…) wants rendered. The engine has one queue
    /// per document, so every request sends the union of all clients' wants.
    @ObservationIgnored private var wants: [String: [RenderJob]] = [:]

    /// Ask for the pages at `scale`, most important first. Cached pages are skipped. Each `client`
    /// replaces only its own wants, so the canvas and the thumbnails don't cancel each other.
    func request(pages: [Int], scale: Float, preview: Bool = false, client: String = "default") {
        wants[client] = pages
            .filter { images[Self.key(page: $0, scale: scale)] == nil }
            .map { RenderJob(page: UInt32($0), scale: scale, tileX: nil, tileY: nil, tileWidth: nil, tileHeight: nil, tag: UInt64($0), preview: preview) }
        submit()
    }

    /// Ask for each page at its own scale (the canvas's whole-page pictures), most important first.
    func request(pageScales: [(page: Int, scale: Float)], client: String) {
        wants[client] = pageScales
            .filter { images[Self.key(page: $0.page, scale: $0.scale)] == nil }
            .map { RenderJob(page: UInt32($0.page), scale: $0.scale, tileX: nil, tileY: nil, tileWidth: nil, tileHeight: nil, tag: UInt64($0.page), preview: false) }
        submit()
    }

    private func submit() {
        // Canvas first (what's on screen), then the others; drop jobs already fulfilled.
        let order = wants.keys.sorted { ($0 == "canvas" ? 0 : 1, $0) < ($1 == "canvas" ? 0 : 1, $1) }
        var seen = Set<String>()
        var jobs: [RenderJob] = []
        for client in order {
            for job in wants[client] ?? [] {
                let key = Self.jobKey(job)
                let have = job.tileX == nil ? images[key] != nil : tiles[key] != nil
                if !have, seen.insert(key).inserted { jobs.append(job) }
            }
        }
        pending = seen
        guard !jobs.isEmpty else { return }
        let engine = engine
        let document = document
        Task.detached { try? engine.requestRenders(document: document, jobs: jobs) }
        startPolling()
    }

    /// Drop rasters after the document changed. The old images stay as placeholders (shown by
    /// `anyImage`) until fresh ones arrive, so pages don't flash white after an edit.
    func invalidate() {
        stale = images
        images = ImageCache()
        tiles.removeAll()
        tileOrder.removeAll()
        pending.removeAll()
        for client in wants.keys { wants[client] = wants[client]?.map { $0 } }
        generation += 1
        submit()
    }

    /// The images from before the last change, used only as placeholders.
    @ObservationIgnored private var stale = ImageCache()

    /// Keep at most `limit` images, dropping those far from `around`.
    func trim(around page: Int, limit: Int = 24, bytes: Int = 256 << 20) {
        lastPage = page
        // Nearest pages first; for one page, the newest picture (the current zoom) first.
        guard images.byKey.count > limit || images.bytes > bytes else { return }
        let sorted = images.byKey.keys.sorted {
            let (a, b) = (abs(pageOf($0) - page), abs(pageOf($1) - page))
            return a != b ? a < b : (arrival[$0] ?? 0) > (arrival[$1] ?? 0)
        }
        var total = 0
        for (i, key) in sorted.enumerated() {
            guard let image = images[key] else { continue }
            total += image.bytesPerRow * image.height
            if i >= limit || total > bytes { images.remove(key, page: pageOf(key)); arrival[key] = nil }
        }
    }

    /// When each picture arrived (a counter), so the newest of a page is kept first.
    @ObservationIgnored private var arrival: [String: Int] = [:]
    @ObservationIgnored private var arrivals = 0

    private func pageOf(_ key: String) -> Int { Int(key.split(separator: "@").first ?? "") ?? 0 }

    private func startPolling() {
        guard polling == nil else { return }
        let engine = engine
        let document = document
        polling = Task { [weak self] in
            var idle = 0
            while !Task.isCancelled {
                let results = await Task.detached { (try? engine.takeRendered(document: document)) ?? [] }.value
                guard let self else { return }
                if results.isEmpty {
                    idle += 1
                    if self.pending.isEmpty || idle > 600 { break }
                } else {
                    idle = 0
                    for result in results { self.store(result) }
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            self?.polling = nil
        }
    }

    private func store(_ result: RenderedImage) {
        if let x = result.tileX, let y = result.tileY {
            let key = Self.tileKey(page: Int(result.page), scale: result.scale, x: Int(x), y: Int(y))
            pending.remove(key)
            guard result.error == nil, result.width > 0, result.height > 0, let image = Self.makeImage(result) else { return }
            tiles[key] = TileImage(page: Int(result.page), scale: result.scale,
                                   rect: CGRect(x: Int(x), y: Int(y), width: Int(result.width), height: Int(result.height)), image: image)
            tileOrder.removeAll { $0 == key }
            tileOrder.append(key)
            generation += 1
            return
        }
        let key = Self.key(page: Int(result.page), scale: result.scale)
        pending.remove(key)
        guard result.error == nil, result.width > 0, result.height > 0, let image = Self.makeImage(result) else { return }
        keep(image, key: key, page: Int(result.page))
    }

    /// Cache a page picture that just arrived.
    func keep(_ image: CGImage, key: String, page: Int) {
        images.insert(image, key: key, page: page)
        arrivals += 1
        arrival[key] = arrivals
        // The byte budget only (callers set their own counts: the organize grid keeps many).
        trim(around: lastPage, limit: .max)
        stale.remove(page: page)
        generation += 1
    }

    nonisolated static func makeImage(_ r: RenderedImage) -> CGImage? {
        let width = Int(r.width), height = Int(r.height)
        guard r.rgba.count >= width * height * 4, let provider = CGDataProvider(data: r.rgba as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Tells every page renderer to drop rasters it can redraw when macOS reports memory pressure.
@MainActor
final class MemoryPressure {
    static let shared = MemoryPressure()
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private let renderers = NSHashTable<PageRenderer>.weakObjects()

    private init() {
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let critical = self.source.data.contains(.critical)
                for renderer in self.renderers.allObjects { renderer.relieve(critical: critical) }
            }
        }
        source.activate()
    }

    func watch(_ renderer: PageRenderer) { renderers.add(renderer) }
}
