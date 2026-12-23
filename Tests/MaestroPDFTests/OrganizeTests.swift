import CoreGraphics
import Foundation
import Testing
@testable import MaestroPDF

@MainActor
struct OrganizeTests {
    private func showcase() throws -> (Engine, DocumentTab) {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
        let engine = Engine()
        let summary = try engine.openFile(path: path, password: nil)
        return (engine, DocumentTab(summary: summary, url: nil, engine: engine))
    }

    @Test func cellGrowsWithZoomButNotItsPadding() {
        #expect(OrganizeLayout.cell(zoom: 1) == CGSize(width: 190, height: 282))
        #expect(OrganizeLayout.cell(zoom: 2) == CGSize(width: 336, height: 476))
        #expect(OrganizeLayout.columns(width: 1000, cell: CGSize(width: 190, height: 282)) == 5)
        #expect(OrganizeLayout.columns(width: 10, cell: CGSize(width: 190, height: 282)) == 1)
    }

    @Test func pagePictureIsCentredAndClearsTheCheckbox() {
        let cell = OrganizeLayout.cell(zoom: 1)
        let portrait = OrganizeLayout.pageRect(cell: cell, page: CGSize(width: 612, height: 792))
        #expect(abs(portrait.midX - cell.width / 2) < 0.5)
        #expect(portrait.maxY <= cell.height - 72 + 0.5)
        let checkbox = CGRect(x: 8, y: 8, width: 20, height: 20).insetBy(dx: -4, dy: -4)
        let wide = OrganizeLayout.pageRect(cell: cell, page: CGSize(width: 2000, height: 200))
        #expect(!wide.intersects(checkbox))
        // A damaged page size is drawn square, never NaN.
        let broken = OrganizeLayout.pageRect(cell: cell, page: CGSize(width: CGFloat.nan, height: 0))
        #expect(broken.width.isFinite && abs(broken.width - broken.height) < 0.5)
    }

    @Test func dropGapsAndMoves() {
        let cells = (0..<4).map { i in (i, CGRect(x: CGFloat(i) * 100, y: 0, width: 100, height: 100)) }
        #expect(OrganizeLayout.gap(at: CGPoint(x: 10, y: 50), cells: cells) == 0)
        #expect(OrganizeLayout.gap(at: CGPoint(x: 90, y: 50), cells: cells) == 1)
        #expect(OrganizeLayout.gap(at: CGPoint(x: 999, y: 50), cells: cells) == 4)
        #expect(OrganizeLayout.moveTarget(gap: 4, pages: [0, 1]) == 2)
        #expect(OrganizeLayout.isNoOpMove(pages: [1, 2], to: 1))
        #expect(!OrganizeLayout.isNoOpMove(pages: [1, 3], to: 1))
    }

    @Test func dragNearAnEdgeAutoscrolls() {
        let visible: ClosedRange<CGFloat> = 100...700
        #expect(OrganizeGrid.autoscrollSpeed(y: 400, visible: visible) == 0)
        #expect(OrganizeGrid.autoscrollSpeed(y: 130, visible: visible) == 0)
        #expect(OrganizeGrid.autoscrollSpeed(y: 112, visible: visible) < 0)
        #expect(OrganizeGrid.autoscrollSpeed(y: 690, visible: visible) > 0)
        // Deeper is faster, and past the edge is faster still, up to a cap.
        #expect(OrganizeGrid.autoscrollSpeed(y: 695, visible: visible) > OrganizeGrid.autoscrollSpeed(y: 680, visible: visible))
        #expect(OrganizeGrid.autoscrollSpeed(y: 760, visible: visible) == OrganizeGrid.autoscrollSpeed(y: 2000, visible: visible))
        // A viewport too short for two edge zones doesn't autoscroll.
        #expect(OrganizeGrid.autoscrollSpeed(y: 10, visible: 0...60) == 0)
    }

    @Test func boxesDraftPicksPages() {
        var d = BoxesDraft()
        #expect(d.pages(current: 2, count: 5) == [0, 1, 2, 3, 4])
        d.range = .current
        #expect(d.pages(current: 2, count: 5) == [2])
        d.range = .pages(2, 9)
        #expect(d.pages(current: 0, count: 5) == [1, 2, 3, 4])
        #expect(abs(LengthUnit.inches.perPoint * 72 - 1) < 1e-9)
    }

    @Test func clickSelectsTogglesAndExtends() throws {
        let (engine, tab) = try showcase()
        defer { try? engine.close(document: tab.id) }
        Organize.click(tab, page: 2, shift: false, command: false)
        #expect(tab.selectedPages == [2])
        Organize.click(tab, page: 5, shift: true, command: false)
        #expect(tab.selectedPages == [2, 3, 4, 5])
        Organize.click(tab, page: 3, shift: false, command: true)
        #expect(tab.selectedPages == [2, 4, 5])
        #expect(Organize.targets(tab) == [2, 4, 5])
        Organize.clearSelection(tab)
        tab.currentPage = 7
        #expect(Organize.targets(tab) == [7])
        Organize.select(tab, [9, 4, 99])
        #expect(tab.selectedPages == [4, 9])
        #expect(tab.currentPage == 4)
    }

    @Test func selectionFieldParsesLikeupstream() throws {
        #expect(try parsePageSelection(text: "1, 12, 16-18", pageCount: 20) == [0, 11, 15, 16, 17])
        #expect(formatPageSelection(pages: [0, 11, 15, 16, 17]) == "1, 12, 16-18")
        #expect(throws: BridgeError.self) { try parsePageSelection(text: "0", pageCount: 20) }
    }

    /// Zooming keeps the page under the pointer, or else the first in view, where it was.
    @Test func zoomKeepsThePageUnderThePointer() throws {
        let small = GridZoomAnchor.Layout(count: 40, cols: 4, cell: CGSize(width: 190, height: 282), top: 20, left: 10, bottom: 20)
        // Pointer over page 10 (row 2, column 2), scrolled 300 pt down.
        let pointer = CGPoint(x: 10 + 2 * 190 + 50, y: 20 + 2 * 282 + 40)
        let (page, above) = try #require(GridZoomAnchor.pick(pointer: pointer, layout: small, offset: 300))
        #expect(page == 10)
        #expect(above == CGFloat(20 + 2 * 282 - 300))
        // At the larger size page 10 is in row 5 of 2 columns: scrolled so it is as far down.
        let large = GridZoomAnchor.Layout(count: 40, cols: 2, cell: CGSize(width: 336, height: 476), top: 20, left: 10, bottom: 20)
        let y = GridZoomAnchor.offset(index: page, above: above, layout: large, viewport: 600)
        #expect(y == CGFloat(20 + 5 * 476) - above)
        #expect(large.cellTop(page) - y == above)
        // No pointer: the first page whose row reaches into view.
        let first = try #require(GridZoomAnchor.pick(pointer: nil, layout: small, offset: 300))
        #expect(first.index == 0)
        #expect(first.above == CGFloat(20 - 300))
        #expect(GridZoomAnchor.pick(pointer: nil, layout: small, offset: 310)?.index == 4)
        // A pointer between cells or past the last page falls back to the first in view.
        #expect(GridZoomAnchor.pick(pointer: CGPoint(x: 2, y: 400), layout: small, offset: 300)?.index == 0)
        // Zooming out at the bottom never scrolls past the end.
        #expect(GridZoomAnchor.offset(index: 39, above: 0, layout: small, viewport: 600) == small.contentHeight - 600)
        #expect(GridZoomAnchor.offset(index: 0, above: 200, layout: small, viewport: 600) == 0)
    }

    /// A middle-button drag pans: the content follows the pointer unless inverted, within bounds.
    @Test func middleDragPans() {
        #expect(MiddlePan.offset(from: 300, pointerDown: 40, invert: false, maxOffset: 1000) == 260)
        #expect(MiddlePan.offset(from: 300, pointerDown: 40, invert: true, maxOffset: 1000) == 340)
        #expect(MiddlePan.offset(from: 10, pointerDown: 40, invert: false, maxOffset: 1000) == 0)
        #expect(MiddlePan.offset(from: 990, pointerDown: -40, invert: false, maxOffset: 1000) == 1000)
        #expect(MiddlePan.offset(from: 0, pointerDown: -40, invert: false, maxOffset: -5) == 0)
    }

    /// Set Page Boxes starts in the unit chosen in Settings.
    @Test func pageBoxesFollowTheUnitsSetting() {
        let saved = Preferences.shared.units
        defer { Preferences.shared.units = saved }
        for unit in MeasureUnit.allCases {
            Preferences.shared.units = unit
            #expect(LengthUnit.preferred.rawValue == unit.rawValue)
        }
    }
}
