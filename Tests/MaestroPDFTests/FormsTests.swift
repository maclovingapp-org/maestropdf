import CoreGraphics
import Foundation
import Testing
@testable import MaestroPDF

/// X01: area overlays map the engine's view space through `PageContext.viewSpace`, which must agree
/// with the shell's rotation-aware PDF mapping at every view rotation.
@MainActor
struct OverlayViewSpaceTests {
    @Test func viewSpaceAgreesWithThePDFMapping() throws {
        let engine = Engine()
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
        let tab = DocumentTab(summary: try engine.openFile(path: path, password: nil), url: nil, engine: engine)
        let base = CGSize(width: 612, height: 792)
        for rotation in 0..<4 {
            let rotated = rotation % 2 == 0 ? base : CGSize(width: base.height, height: base.width)
            let ctx = PageContext(tab: tab, page: 0, pointSize: rotated, scale: 1.5, rotation: rotation, unrotatedSize: base)
            for v in [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 700), CGPoint(x: 612, y: 792)] {
                let o = ctx.overlayPoint(v)
                let viaPDF = ctx.toView(CGPoint(x: v.x, y: base.height - v.y))
                #expect(abs(o.x - viaPDF.x) < 0.001 && abs(o.y - viaPDF.y) < 0.001, "rotation \(rotation) point \(v)")
                let back = ctx.viewSpacePoint(o)
                #expect(abs(back.x - v.x) < 0.001 && abs(back.y - v.y) < 0.001)
            }
            let r = ctx.viewSpaceRect(ctx.overlayRect(x0: 40, y0: 60, x1: 184, y1: 82))
            #expect(abs(r[0] - 40) < 0.001 && abs(r[1] - 60) < 0.001 && abs(r[2] - 184) < 0.001 && abs(r[3] - 82) < 0.001)
        }
    }
}

struct FormsTests {
    /// View space round-trips through every view rotation.
    @Test(arguments: [0, 1, 2, 3])
    func geometryRoundTrips(turns: Int) {
        let g = FormGeometry(pageSize: CGSize(width: 600, height: 800), quarterTurns: turns, scale: 1.5)
        let r = FormViewRect(x: 40, y: 60, width: 144, height: 22)
        let back = g.toView(g.toOverlay(r))
        #expect(abs(back.x - r.x) < 0.001 && abs(back.y - r.y) < 0.001)
        #expect(abs(back.width - r.width) < 0.001 && abs(back.height - r.height) < 0.001)
    }

    @Test func aQuarterTurnPutsTheTopLeftCornerTopRight() {
        let g = FormGeometry(pageSize: CGSize(width: 600, height: 800), quarterTurns: 1, scale: 1)
        #expect(g.toOverlay(CGPoint(x: 0, y: 0)) == CGPoint(x: 800, y: 0))
        // The page's top edge is on the right: a screen move right is a move up the unturned page.
        let d = g.viewDelta(CGSize(width: 10, height: 0))
        #expect(abs(d.width) < 0.001 && abs(d.height + 10) < 0.001)
    }

    @Test func cornerDragsResizeAndKeepProportionsWithShift() {
        let r = CGRect(x: 100, y: 100, width: 96, height: 32)
        let free = FieldDrag.corner(left: false, top: false).apply(to: r, delta: CGSize(width: 24, height: 0), keepRatio: false)
        #expect(free == CGRect(x: 100, y: 100, width: 120, height: 32))
        let kept = FieldDrag.corner(left: false, top: false).apply(to: r, delta: CGSize(width: 48, height: 0), keepRatio: true)
        #expect(abs(kept.width / kept.height - 3) < 0.001)
        #expect(FieldDrag.move.apply(to: r, delta: CGSize(width: 5, height: 6), keepRatio: true) == r.offsetBy(dx: 5, dy: 6))
    }

    @Test func nameListsReadAsSentences() {
        #expect(NameList.sentence([]) == "")
        #expect(NameList.sentence(["a"]) == "a")
        #expect(NameList.sentence(["a", "b"]) == "a and b")
        #expect(NameList.sentence(["a", "b", "c"]) == "a, b and c")
        #expect(NameList.sentence(["1", "2", "3", "4", "5", "6", "7"]) == "1, 2, 3, 4, 5, 6, …")
    }

    @Test func listRowsMatchTheEngine() {
        let rows = FormListRows(top: 0, inset: 2, row: 13.8, size: 12)
        #expect(ListRowsMath.visible(rows, height: 54) == 3)
        #expect(ListRowsMath.topShowing(current: 0, selected: [5], visible: 3, count: 8) == 3)
        #expect(ListRowsMath.topShowing(current: 0, selected: [1], visible: 3, count: 8) == 0)
    }

    @Test func fieldPropertiesTabsFollowTheKind() {
        #expect(FieldPropertiesTab.tabs(for: .text) == [.general, .appearance, .position, .options, .format, .validate, .calculate, .actions])
        #expect(FieldPropertiesTab.tabs(for: .signature) == [.general, .appearance, .position, .actions])
        #expect(FieldPropertiesTab.tabs(for: .checkBox) == [.general, .appearance, .position, .options, .actions])
    }

    @Test func everyFieldToolHasACommand() {
        let ids = Set(commands().map(\.id))
        for tool in FieldTools.all { #expect(ids.contains(tool.command), "\(tool.command)") }
        #expect(FieldTools.tool(for: "form.add.date") == .date)
    }

    /// The selection behaves as the upstream app's: Shift/⌘-click adds and removes; the anchor moves on.
    @MainActor @Test func selectionExtendsAndShrinks() {
        let s = FormDocState(id: 1)
        let a = WidgetKey(name: "a", widget: 0), b = WidgetKey(name: "b", widget: 0), c = WidgetKey(name: "a", widget: 1)
        s.select(a, extend: false)
        s.select(b, extend: true)
        s.select(c, extend: true)
        #expect(s.selection == [a, b, c])
        #expect(s.selectedNames == ["a", "b"])
        s.select(a, extend: true)
        #expect(s.selected == b && s.also == [c])
        s.makeAnchor(c)
        #expect(s.selected == c && s.also == [b])
        s.select(b, extend: false)
        #expect(s.selection == [b])
    }
}

/// Filling-in follow-ups: on-screen text sizes, list box keys, the calculation trace pill and
/// values drawn before their page re-renders.
@MainActor
struct FormsFillingTests {
    private func showcase() throws -> (Engine, DocumentSummary) {
        let engine = Engine()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let doc = try engine.openFile(path: root.appendingPathComponent("Fixtures/showcase.pdf").path, password: nil)
        return (engine, doc)
    }

    private func added(_ engine: Engine, _ doc: DocumentSummary, _ tool: FormFieldTool, _ rect: FormViewRect) throws -> FormFieldInfo {
        let r = try engine.formAddField(document: doc.id, page: 0, rect: rect, click: rect.width == 0, tool: tool, join: nil)
        let name = try #require(r.added?.name)
        return try #require(try engine.formFields(document: doc.id).first { $0.name == name })
    }

    @Test func autoSizedTextShrinksToTheBoxAndFixedSizesStay() throws {
        let (engine, doc) = try showcase()
        var f = try added(engine, doc, .text, FormViewRect(x: 40, y: 600, width: 80, height: 22))
        let w = try #require(f.widgets.first)
        f.fontSize = 0
        let short = FormTextSizing.textSize(f, w, text: "ab")
        let long = FormTextSizing.textSize(f, w, text: String(repeating: "W", count: 60))
        #expect(short > long && long >= 4 && short <= 22)
        // The size is what fits the box less the padding: 22 − 6 pt over 1.15.
        #expect(abs(short - 16 / 1.15) < 0.01)
        f.fontSize = 9
        #expect(FormTextSizing.textSize(f, w, text: String(repeating: "W", count: 60)) == 9)
        #expect(FormTextSizing.screenFont(f, w, text: "x", zoom: 2) == 18)
        #expect(FormTextSizing.screenFont(f, w, text: "x", zoom: 0.01) == 3)
        // A comb's cells are sized by their height only.
        f.fontSize = 0
        f.comb = true
        #expect(FormTextSizing.textSize(f, w, text: String(repeating: "W", count: 60)) == formCombAutoTextSize(height: 16))
    }

    @Test func aFieldThatDoesNotScrollKeepsWhatFits() throws {
        let (engine, doc) = try showcase()
        let f = try added(engine, doc, .text, FormViewRect(x: 40, y: 640, width: 60, height: 20))
        let original = try engine.formFieldDraft(document: doc.id, name: f.name, widget: 0)
        var edited = original
        edited.flags |= FieldFlag.doNotScroll
        edited.fontSize = 12
        _ = try engine.formApplyFieldDraft(document: doc.id, original: original, edited: edited)
        let fitted = try #require(try engine.formFitTyping(document: doc.id, name: f.name, widget: 0, before: "", after: String(repeating: "W", count: 100)))
        #expect(fitted.text.count < 100 && Int(fitted.caret) == fitted.text.count)
    }

    @Test func listArrowsStepOneOptionAndStopAtTheEnds() {
        let options = ["a", "b", "c"].map { FormOption(export: $0, display: $0.uppercased()) }
        var f = FormFieldInfo(
            name: "list", object: 1, kind: .list, value: [], defaultValue: [], displayValue: "", draftText: "", flags: 0, maxLen: nil,
            options: options, quadding: 0, tooltip: nil, fontSize: 0, widgets: [], dateFormat: nil, readOnly: false, required: false,
            locked: false, fillable: true, multiline: false, password: false, comb: false, editableCombo: false, multiSelect: false,
            hasButtonAction: false)
        // None selected counts as the first, as upstream.
        #expect(ListKeys.step(f, down: true) == ["b"])
        #expect(ListKeys.step(f, down: false) == nil)
        f.value = ["c"]
        #expect(ListKeys.step(f, down: true) == nil)
        #expect(ListKeys.step(f, down: false) == ["b"])
        f.options = []
        #expect(ListKeys.step(f, down: true) == nil)
    }

    @Test func theTracePillIsDrawnByThePageAtTheViewportTop() {
        let page = CGSize(width: 600, height: 800)
        // The viewport's top inside the page.
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 0, y: 100, width: 600, height: 500), page: page, gap: 12, columns: false) == CGPoint(x: 300, y: 126))
        // The page starts lower in the viewport: the spot is above it, beyond the gap.
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 0, y: -200, width: 600, height: 500), page: page, gap: 12, columns: false) == nil)
        // In the gap: the half next to the page belongs to it, the other half to the one before.
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 0, y: -30, width: 600, height: 500), page: page, gap: 12, columns: false) != nil)
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 0, y: 780, width: 600, height: 500), page: page, gap: 12, columns: false) == nil)
        // Two pages side by side: only the one under the viewport's centre line.
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 700, y: 100, width: 600, height: 500), page: page, gap: 12, columns: true) == nil)
        #expect(CalculationOrderPageLayer.pillCenter(visible: CGRect(x: 700, y: 100, width: 600, height: 500), page: page, gap: 12, columns: false) != nil)
    }

    @Test func changedValuesAreUnbakedOnEveryPageOfTheField() throws {
        let (engine, doc) = try showcase()
        let f = try added(engine, doc, .text, FormViewRect(x: 40, y: 680, width: 120, height: 20))
        let before = try engine.formFields(document: doc.id)
        _ = try engine.formSetValue(document: doc.id, name: f.name, value: .text(text: "new"))
        let after = try engine.formFields(document: doc.id)
        #expect(FormDocState.changedValues(before, after) == [UnbakedKey(name: f.name, page: 0)])
        #expect(FormDocState.changedValues(after, after).isEmpty)
        let s = FormDocState(id: doc.id)
        s.unbaked = [UnbakedKey(name: "a", page: 0), UnbakedKey(name: "b", page: 1)]
        s.baked(page: 0)
        #expect(s.unbaked == [UnbakedKey(name: "b", page: 1)])
    }
}
