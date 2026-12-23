import Foundation
import Testing
@testable import MaestroPDF

struct HomeTests {
    @Test func sizesReadAsupstreamShowsThem() {
        let us = Locale(identifier: "en_US")
        #expect(HomeFormat.size(512, locale: us) == "512 bytes")
        #expect(HomeFormat.size(1, locale: us) == "1 byte")
        #expect(HomeFormat.size(1536, locale: us) == "1.5 KB")
        #expect(HomeFormat.size(5 * 1024 * 1024, locale: us) == "5.0 MB")
    }

    @Test func sizesUseTheRegionsDecimalSeparator() {
        #expect(HomeFormat.size(1536, locale: Locale(identifier: "de_DE")) == "1,5 KB")
    }

    @Test func agoReadsRelativeThenAsADate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let t = Int64(now.timeIntervalSince1970)
        let us = Locale(identifier: "en_US")
        #expect(HomeFormat.ago(t - 10, now: now, locale: us) == "just now")
        #expect(HomeFormat.ago(t - 5 * 60, now: now, locale: us) == "5 min. ago")
        #expect(HomeFormat.ago(t - 3 * 3600, now: now, locale: us) == "3 hr. ago")
        #expect(HomeFormat.ago(t - 86_400 - 60, now: now, locale: us) == "yesterday")
        #expect(HomeFormat.ago(t - 3 * 86_400, now: now, locale: us) == "3 days ago")
        let old = Date(timeIntervalSince1970: TimeInterval(t - 30 * 86_400))
        #expect(HomeFormat.ago(t - 30 * 86_400, now: now, locale: us) == old.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(us)))
        #expect(HomeFormat.ago(t - 86_400 - 60, now: now, locale: Locale(identifier: "de_DE")) == "gestern")
        #expect(HomeFormat.utcStamp(0) == "1970-01-01 00:00 UTC")
    }

    @Test func blankPaperFollowsTheRegion() {
        #expect(HomeFormat.blankPaper(region: "US").width == 612)
        #expect(HomeFormat.blankPaper(region: "DE").width == 595.28)
    }

    @Test func dragPayloadsRoundTrip() {
        let file = CombineDrag.file(42, revision: 7)
        #expect(CombineDrag.parseFile(file)! == (42, 7))
        #expect(CombineDrag.parsePage(file) == nil)
        let page = CombineDrag.page(3, nth: 5, revision: 9)
        #expect(CombineDrag.parsePage(page)! == (3, 5, 9))
        #expect(CombineDrag.parseFile("hello") == nil)
    }

    @Test func zoomStepsStopAtTheEnds() {
        #expect(CombineStore.zoomStep(1, larger: true) == 1.25)
        #expect(CombineStore.zoomStep(1, larger: false) == 0.8)
        #expect(CombineStore.zoomStep(5, larger: true) == 5)
        #expect(CombineStore.zoomStep(0.6, larger: false) == 0.6)
    }

    @Test func pinnedFoldersAreCleanedAndCapped() {
        #expect(cleanFolderPath(path: "relative/path") == nil)
        #expect(cleanFolderPath(path: "/Users/me/Scans/") == "/Users/me/Scans")
        let restored = restorePinnedFolders(folders: ["/a", "/a", "x", "/b", "/c", "/d", "/e", "/f", "/g", "/h", "/i"])
        #expect(restored.count == 8)
        #expect(restored.first == "/a")
    }

    @Test func combineListThroughTheBridge() throws {
        let engine = Engine()
        let list = engine.newCombineList()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
        _ = try list.addPaths(engine: engine, paths: [fixture, fixture])
        let state = try list.state(engine: engine)
        #expect(state.rows.count == 2)
        #expect(state.blocker == nil)
        let result = try list.combine(engine: engine)
        #expect(result.document.pages.count == 26)
    }

    private func cell(_ file: UInt64, page: UInt32?) -> GridCell {
        GridCell(fileIndex: UInt32(file), fileId: file, page: page.map { GridPage(nth: $0, page: $0, of: 9) },
                 selected: false, fileGap: 0, pageGap: 0)
    }

    /// An expanded file's pages share one band per row: joined between neighbours of the same
    /// file, open at the row's ends and at another file.
    @Test func expandedPagesShareOneBandPerRow() {
        let cells = [cell(1, page: nil), cell(2, page: 0), cell(2, page: 1), cell(2, page: 2), cell(3, page: 0), cell(3, page: 1)]
        #expect(CombineGrid.band(cells: cells, index: 0, columns: 3) == nil)
        #expect(CombineGrid.band(cells: cells, index: 1, columns: 3) == CombineBand(leading: false, trailing: true))
        // Last of its row: no join to the next row's first card.
        #expect(CombineGrid.band(cells: cells, index: 2, columns: 3) == CombineBand(leading: true, trailing: false))
        #expect(CombineGrid.band(cells: cells, index: 3, columns: 3) == CombineBand(leading: false, trailing: false))
        #expect(CombineGrid.band(cells: cells, index: 4, columns: 3) == CombineBand(leading: false, trailing: true))
        #expect(CombineGrid.band(cells: cells, index: 5, columns: 3) == CombineBand(leading: true, trailing: false))
    }

    /// A dragged card near the top or bottom edge scrolls the grid 12 pt a frame.
    @Test func draggingNearTheEdgesScrolls() {
        #expect(CombineGrid.edgeDelta(y: 10, viewport: 500) == -12)
        #expect(CombineGrid.edgeDelta(y: 250, viewport: 500) == 0)
        #expect(CombineGrid.edgeDelta(y: 470, viewport: 500) == 12)
        #expect(CombineGrid.edgeDelta(y: 520, viewport: 500) == 0)
        #expect(CombineGrid.edgeDelta(y: 10, viewport: 60) == 0)
    }

    /// Renders of files no longer listed are dropped from the thumbnail cache.
    @MainActor @Test func thumbnailsOfRemovedFilesGo() async throws {
        let model = AppModel()
        let engine = model.engine
        let store = CombineStore()
        store.bind(model)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
        _ = try store.list.addPaths(engine: engine, paths: [fixture])
        store.refresh()
        let row = try #require(store.rows.first)
        _ = store.thumbnails.image(id: row.id, group: row.group, page: 0, side: 128)
        for _ in 0..<200 where store.thumbnails.cachedCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.thumbnails.cachedCount == 1)
        store.remove(file: row.id)
        #expect(store.thumbnails.cachedCount == 0)
        store.undo()
        #expect(store.rows.count == 1)
    }

    /// Unlock…'s prompt shows under the control it was asked from, and only there.
    @MainActor @Test func unlockPromptFollowsItsAnchor() {
        let store = CombineStore()
        store.unlocking = [7]
        store.unlockAnchor = .row(7)
        #expect(store.unlockBinding(.row(7)).wrappedValue)
        #expect(!store.unlockBinding(.toolbar).wrappedValue)
        #expect(!store.unlockBinding(.card(7)).wrappedValue)
        // Closing another anchor's popover leaves this one.
        store.unlockBinding(.toolbar).wrappedValue = false
        #expect(store.unlocking == [7])
        store.unlockBinding(.row(7)).wrappedValue = false
        #expect(store.unlocking == nil)
    }
}
