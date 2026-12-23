import Foundation
import Testing
@testable import MaestroPDF

/// The Measure panel's drawing-scale arithmetic (upstream `measure_ui` tests), the action and
/// stamp codings, and the compare shading.
@MainActor
struct ReviewToolsTests {
    @Test func typedRatiosAreReadLeniently() {
        #expect(MeasureMath.parseRatio("1:200") == 200)
        #expect(MeasureMath.parseRatio(" 1 : 50 ") == 50)
        #expect(MeasureMath.parseRatio("1/20") == 20)
        #expect(MeasureMath.parseRatio("250") == 250)
        #expect(MeasureMath.parseRatio("1:2,5") == 2.5)
        #expect(MeasureMath.parseRatio("2:1") == 0.5)
        #expect(MeasureMath.parseRatio("1:0.001") == 1e-3)
    }

    @Test func invalidRatiosAreRefused() {
        for bad in ["", " ", ":", "1:", ":50", "1:0", "0", "-5", "1:-5", "0:5", "abc", "1:abc", "1:50:2", "1:inf", "NaN", "1e12", "1:1e12", "1:0.0001", "1:1e-6"] {
            #expect(MeasureMath.parseRatio(bad) == nil, "\(bad)")
        }
    }

    @Test func ratiosAreWrittenAsPeopleSayThem() {
        #expect(MeasureMath.formatRatio(50) == "1:50")
        #expect(MeasureMath.formatRatio(2.5) == "1:2.5")
        #expect(MeasureMath.formatRatio(0.5) == "1:0.5")
        #expect(MeasureMath.formatRatio(1.234) == "1:1.234")
        for n in MeasureMath.ratios {
            #expect(MeasureMath.parseRatio(MeasureMath.formatRatio(n)) == n)
        }
    }

    @Test func theRatioFieldFollowsTheScaleFields() {
        let s = MeasureState()
        for n in [50, 2.5, 1.234, 0.001, 1e9] {
            #expect(MeasureMath.setRatio(s, n))
            MeasureMath.syncRatioText(s, display: "pt")
            #expect(s.ratioText == MeasureMath.formatRatio(n), "1:\(n)")
        }
        #expect(MeasureMath.setRatio(s, 50))
        s.pageUnit = .cm
        MeasureMath.syncRatioText(s, display: "pt")
        #expect(s.ratioText == "1:5")
        s.pageUnit = .mm
        s.realDistance = 0.1
        MeasureMath.syncRatioText(s, display: "pt")
        #expect(s.ratioText == "1:100")
        s.unit = "ft"
        MeasureMath.syncRatioText(s, display: "pt")
        #expect(s.ratioText == "")
    }

    @Test func anUnusableRatioChangesNothing() {
        let s = MeasureState()
        let before = (s.drawingPoints, s.realDistance, s.unit)
        for n in [0, -1, Double.nan, .infinity] { #expect(!MeasureMath.setRatio(s, n)) }
        #expect(s.drawingPoints == before.0 && s.realDistance == before.1 && s.unit == before.2)
    }

    @Test func thePageUnitFollowsTheRealUnit() {
        #expect(MeasureMath.pageUnit(picked: nil, unit: "mm", display: "in") == .mm)
        #expect(MeasureMath.pageUnit(picked: nil, unit: "ft", display: "in") == .in)
        #expect(MeasureMath.pageUnit(picked: .cm, unit: "mm", display: "in") == .cm)
        #expect(MeasureMath.pageUnit(picked: nil, unit: "ft", display: "yd") == .pt)
    }

    @Test func customActionsRoundTripInupstreamsFormat() {
        let steps = actionSteps()
        var watermark = steps.first { $0.id == "add_watermark" }!
        watermark.arg = "DRAFT"
        let sanitize = steps.first { $0.id == "sanitize" }!
        let action = GuidedAction(name: "Mine", description: "Mark drafts", steps: [watermark, sanitize], builtin: false)
        let data = GuidedActionCoding.encode([action])!
        let back = GuidedActionCoding.decode(data)
        #expect(back == [action])
        #expect(GuidedActionCoding.decode(Data("[{\"name\":1}]".utf8)).isEmpty)
    }

    @Test func compareShadingSkipsInsertionsOnTheOldSide() {
        let r = DisplayRect(x: 10, y: 10, width: 20, height: 10)
        let inserted = CompareChange(kind: .inserted, old: CompareSide(text: "", page: 0, rects: [], near: nil), new: CompareSide(text: "new", page: 0, rects: [r], near: nil))
        let covered = VisualDifference(page: 0, rect: r, oldRect: r)
        let apart = VisualDifference(page: 0, rect: DisplayRect(x: 200, y: 200, width: 5, height: 5), oldRect: DisplayRect(x: 200, y: 200, width: 5, height: 5))
        let result = FileComparison(changes: [inserted], visual: [covered, apart], replaced: 0, inserted: 1, deleted: 0, identical: false, pages: [])
        var state = CompareState(old: 1, new: 2, result: result, selected: nil, sideBySide: true)
        #expect(CompareShading.marks(state, old: false).count == 2) // the insertion + the uncovered region
        #expect(CompareShading.marks(state, old: true).count == 2) // no insertion side; both regions
        state.showText = false
        #expect(CompareShading.marks(state, old: false).count == 1)
        state.showVisual = false
        #expect(CompareShading.marks(state, old: false).isEmpty)
    }

    @Test func tagsCollapseAndFilter() {
        func tag(_ n: UInt32, parent: UInt32?, depth: UInt32, kind: String) -> TagRecord {
            TagRecord(num: n, generation: 0, parentNum: parent, parentGeneration: parent.map { _ in 0 }, depth: depth, kind: kind, title: nil, actualText: nil, alt: nil, language: nil, page: nil)
        }
        let tags = [tag(1, parent: nil, depth: 0, kind: "Document"), tag(2, parent: 1, depth: 1, kind: "P"), tag(3, parent: 1, depth: 1, kind: "Figure")]
        #expect(TagsData.visible(tags, query: "", collapsed: []).count == 3)
        #expect(TagsData.visible(tags, query: "", collapsed: [TagID(num: 1, generation: 0)]).count == 1)
        #expect(TagsData.visible(tags, query: "figure", collapsed: []).map(\.num) == [1, 3])
    }
}
