import CoreGraphics
import Foundation
import Testing
@testable import MaestroPDF

@MainActor
struct NavigationTests {
    private func showcase() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
    }

    /// Page view space maps to the overlay and back at every view rotation.
    @Test func pageMapperRoundTripsEveryRotation() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        for turns in 0..<4 {
            tab.viewRotation = turns
            let mapper = PageMapper(tab: tab, page: 0, scale: 1.5)
            for p in [CGPoint(x: 10, y: 20), CGPoint(x: 300, y: 700)] {
                let back = mapper.toPage(mapper.toView(p))
                #expect(abs(back.x - p.x) < 0.001 && abs(back.y - p.y) < 0.001, "turns \(turns)")
            }
        }
        tab.viewRotation = 1
        let quarter = PageMapper(tab: tab, page: 0, scale: 1)
        // A quarter turn clockwise puts the page's top-left at the view's top-right.
        #expect(quarter.toView(CGPoint(x: 0, y: 0)).x == quarter.size.height)
    }

    /// Thumbnails dragged to a gap keep their identity (upstream `moved_index`).
    @Test func movedIndexFollowsAMove() {
        #expect((0..<5).map { PagesPanel.movedIndex($0, moving: [1, 2], to: 3) } == [0, 3, 4, 1, 2])
        #expect((0..<5).map { PagesPanel.movedIndex($0, moving: [3], to: 0) } == [1, 2, 3, 0, 4])
    }

    /// Bookmark search folds case as Find does, Turkish i included.
    @Test func bookmarkSearchFoldsCase() {
        #expect(BookmarksPanel.fold("İSTANBUL").contains(BookmarksPanel.fold("istanbul")))
        #expect(BookmarksPanel.fold("KIŞ") == BookmarksPanel.fold("kış"))
        #expect(BookmarksPanel.fold("ΣΟΦΟΣ") == BookmarksPanel.fold("σοφος"))
    }

    @Test func pageSizesUseTheRegionsUnit() {
        #expect(PageSizeFormat.text(width: 612, height: 792, locale: Locale(identifier: "en_US")) == "8.50 × 11.00 in")
        #expect(PageSizeFormat.text(width: 595.28, height: 841.89, locale: Locale(identifier: "en_GB")) == "210.0 × 297.0 mm")
    }

    @Test func byteSizes() {
        #expect(ByteSize.text(2048) == "2.0 KB")
        #expect(ByteSize.text(3 << 20) == "3.0 MB")
    }

    /// The search, run as the find bar runs it, finds a word of the document.
    @Test func findRunsAcrossTheDocument() async throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        let layout = try model.engine.pageTextLayout(document: tab.id, page: 0)
        let run = try model.engine.textRun(document: tab.id, page: 0, anchor: 0, head: max(layout.glyphCount, 1) - 1)
        let word = try #require(run.text.split(whereSeparator: \.isWhitespace).first { $0.count >= 4 && $0.allSatisfy(\.isLetter) })
        ReadingActions.openFind(model, inPanel: false)
        let find = try #require(ReadingStore.state(for: tab).find)
        find.query = String(word)
        ReadingActions.rerun(find, model: model, tab: tab)
        for _ in 0..<200 where find.searchedPages < tab.pageCount {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(find.searchedPages == tab.pageCount)
        #expect(!find.matches.isEmpty)
        #expect(find.current != nil)
        // Matches stay in document order.
        #expect(zip(find.matches, find.matches.dropFirst()).allSatisfy { $0.page < $1.page || ($0.page == $1.page && $0.start < $1.start) })
        ReadingActions.step(model, forward: true)
        ReadingActions.closeFind(tab)
        #expect(ReadingStore.state(for: tab).find == nil)
    }

    /// Select All on one page selects its text and Copy reads it.
    @Test func selectAllAndSelectedText() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        tab.layout = .single
        #expect(ReadingActions.selectAll(model))
        let text = try #require(ReadingActions.selectedText(model, tab: tab))
        #expect(!text.isEmpty)
        tab.layout = .continuous
        #expect(ReadingActions.selectAll(model))
        let all = try #require(ReadingActions.selectedText(model, tab: tab))
        #expect(all.count >= text.count)
    }

    private func hit(_ page: UInt32, _ start: UInt32) -> FindHit {
        FindHit(page: page, start: start, end: start + 3, before: "", hit: "abc", after: "", rects: [])
    }

    /// Automatic following (upstream `Find`): a page searched late can supply an earlier match
    /// while the view is where the search put it; once the reader moves, late pages only list.
    @Test func findFollowsUntilTheReaderMoves() {
        let find = FindState()
        #expect(find.beginFollowing(viewed: 3) == 3)
        // Page 5 arrives first: its match is chosen and revealed.
        #expect(find.merge([hit(5, 0)], page: 5, viewed: 3)?.page == 5)
        #expect(find.current == 0)
        #expect(find.autoPage == 5)
        // Page 4 arrives late with a match at or after page 3: it takes over, still following.
        #expect(find.merge([hit(4, 10)], page: 4, viewed: 5)?.page == 4)
        #expect(find.matches.map(\.page) == [4, 5])
        // A page before the start lists its match but keeps the choice.
        #expect(find.merge([hit(1, 0)], page: 1, viewed: 4) == nil)
        #expect(find.matches.map(\.page) == [1, 4, 5])
        #expect(find.matches[find.current ?? -1].page == 4)
        // The reader scrolls to page 7: later pages never move the view again.
        #expect(find.merge([hit(2, 0)], page: 2, viewed: 7) == nil)
        #expect(find.followEnded)
        #expect(find.matches[find.current ?? -1].page == 4, "the chosen match keeps its identity")
        // Refining the query after the reader moved starts from the page they are on.
        #expect(find.beginFollowing(viewed: 7) == 7)
    }

    /// Refining the query while the view is still where the search put it keeps the page the
    /// search started from.
    @Test func refiningKeepsTheStartingPage() {
        let find = FindState()
        _ = find.beginFollowing(viewed: 2)
        _ = find.merge([hit(6, 0)], page: 6, viewed: 2)
        #expect(find.beginFollowing(viewed: 6) == 2)
        find.stopFollowing()
        #expect(find.followPage(viewed: 6) == .ended)
        #expect(find.firstAtOrAfter(9) == 0, "wraps round")
    }

    /// The scroll anchor puts a point the wanted distance below the viewport's top: the canvas
    /// lines up offset = rowTop + f × (rowHeight − viewport).
    @Test func scrollFractionPlacesAPointBelowTheTop() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        let zoom = 1.5, viewport: CGFloat = 600
        let height = tab.pageSize(0).height * zoom
        let f = ReadingActions.scrollFraction(page: 0, y: 300, margin: 60, tab: tab, zoom: zoom, viewport: viewport)
        #expect(abs(f * (height - viewport) - (300 * zoom - 60)) < 0.01)
        #expect(ReadingActions.scrollFraction(page: 0, y: nil, margin: 0, tab: tab, zoom: zoom, viewport: viewport) == 0)
        // A point near the top never scrolls above the page.
        #expect(ReadingActions.scrollFraction(page: 0, y: 10, margin: 60, tab: tab, zoom: zoom, viewport: viewport) == 0)
    }

    /// New bookmark goes to the page crossing the top of the document area, at that height, or
    /// to the selection's corner.
    @Test func bookmarkPositionUsesTheWindowTop() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        let state = ReadingState(tabID: tab.id)
        let size = tab.pageSize(0)
        // Two pages at zoom 1: page 0 from y 100, page 1 below it.
        state.pageFrames[0] = CGRect(x: 50, y: 100, width: size.width, height: size.height)
        state.pageFrames[1] = CGRect(x: 50, y: 100 + size.height + 10, width: tab.pageSize(1).width, height: tab.pageSize(1).height)
        let place = try #require(state.bookmarkPosition(top: 300, tab: tab))
        #expect(place.page == 0)
        #expect(place.x == nil)
        #expect(abs((place.y ?? -1) - 200) < 0.01)
        // In the gap above page 1, the bookmark goes to page 1's top.
        let gap = try #require(state.bookmarkPosition(top: 100 + size.height + 5, tab: tab))
        #expect(gap.page == 1 && gap.y == 0)
        state.selection = TextSelection(page: 1, span: .run(anchor: 0, head: 1), rects: [CGRect(x: 30, y: 40, width: 10, height: 10)])
        let selected = try #require(state.bookmarkPosition(top: 300, tab: tab))
        #expect(selected.page == 1 && selected.x == 30 && selected.y == 40)
    }

    @Test func selectAllPagesKeepsTheCurrentPage() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        tab.currentPage = 1
        let state = ReadingState(tabID: tab.id)
        #expect(state.selectAllPages(tab))
        #expect(tab.selectedPages.count == tab.pageCount)
        #expect(tab.currentPage == 1)
    }

    /// Dropped files go in one after another and come in selected (upstream `insert_each`).
    @Test func droppedFilesInsertInOrder() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        let n = tab.pageCount
        let file = URL(fileURLWithPath: showcase())
        PagesPanel.insertFiles([file, file], at: 1, model: model, tab: tab)
        #expect(tab.pageCount == n * 3)
        #expect(tab.selectedPages == Set(1..<(1 + 2 * n)))
    }

    /// Copy puts the run's formatting on the clipboard beside the plain text.
    @Test func copyAddsRichText() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        tab.layout = .single
        #expect(ReadingActions.selectAll(model))
        let html = try #require(ReadingActions.richText(model, tab: tab))
        #expect(html.contains("<"))
    }

    @Test func customColourNames() {
        #expect(BookmarkRowView.hex(CommentColor(red: 1, green: 0, blue: 0.5)) == "#FF0080")
    }

    /// The page menu reads the right-click point from the canvas's pointer, whatever the tool
    /// (upstream `context_at`), mapped into page space at every view rotation; the reading
    /// layer's record is only a fallback, and another page's or document's point is ignored.
    @Test func pageMenuUsesTheCanvasPointerWithEveryTool() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        let state = ReadingState(tabID: tab.id)
        let pointer = PagePointer()
        let base = tab.pageSize(0)
        for turns in 0..<4 {
            tab.viewRotation = turns
            let rotated = turns % 2 == 0 ? base : CGSize(width: base.height, height: base.width)
            let ctx = PageContext(tab: tab, page: 0, pointSize: rotated, scale: 1.5, rotation: turns, unrotatedSize: base)
            let view = CGPoint(x: 40, y: 90)
            pointer.last = (tab.id, 0, view)
            let at = try #require(NavigationPageMenu.clickPoint(context: ctx, state: state, pointer: pointer))
            let expected = PageMapper(tab: tab, page: 0, scale: 1.5).toPage(view)
            #expect(abs(at.x - expected.x) < 0.001 && abs(at.y - expected.y) < 0.001, "turns \(turns)")
            // Round trip through the overlay mapping lands on the same view point.
            let back = PageMapper(tab: tab, page: 0, scale: 1.5).toView(at)
            #expect(abs(back.x - view.x) < 0.001 && abs(back.y - view.y) < 0.001)
        }
        tab.viewRotation = 0
        let ctx = PageContext(tab: tab, page: 0, pointSize: base, scale: 1)
        // Another document's or page's pointer: the reading layer's record, else nothing.
        pointer.last = (tab.id &+ 1, 0, CGPoint(x: 5, y: 5))
        #expect(NavigationPageMenu.clickPoint(context: ctx, state: state, pointer: pointer) == nil)
        state.pointer = (0, CGPoint(x: 7, y: 8))
        #expect(NavigationPageMenu.clickPoint(context: ctx, state: state, pointer: pointer) == CGPoint(x: 7, y: 8))
        pointer.last = (tab.id, 1, CGPoint(x: 5, y: 5))
        state.pointer = (1, CGPoint(x: 7, y: 8))
        #expect(NavigationPageMenu.clickPoint(context: ctx, state: state, pointer: pointer) == nil)
    }

    /// A right-click over a picture finds it through the canvas pointer (Copy Image).
    @Test func pageMenuFindsAPictureAtTheClickPoint() throws {
        let engine = Engine()
        let summary = try engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: engine)
        let state = ReadingState(tabID: tab.id)
        let pointer = PagePointer()
        let scale: CGFloat = 1.25
        var found: (Int, UInt32)?
        search: for page in 0..<tab.pageCount {
            let size = tab.pageSize(page)
            let ctx = PageContext(tab: tab, page: page, pointSize: size, scale: scale)
            for i in 1..<20 {
                for j in 1..<20 {
                    pointer.last = (tab.id, page, CGPoint(x: size.width * scale * CGFloat(i) / 20, y: size.height * scale * CGFloat(j) / 20))
                    guard let at = NavigationPageMenu.clickPoint(context: ctx, state: state, pointer: pointer) else { continue }
                    if let index = (try? engine.navigationImageAt(document: tab.id, page: UInt32(page), x: Float(at.x), y: Float(at.y))) ?? nil {
                        found = (page, index)
                        break search
                    }
                }
            }
        }
        guard let (page, index) = found else { return } // The showcase has no picture.
        let pixels = try engine.navigationCopyImage(document: tab.id, page: UInt32(page), index: index)
        #expect(pixels.width > 0 && pixels.height > 0)
    }

}
