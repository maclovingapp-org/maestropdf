import AppKit
import Testing
@testable import MaestroPDF

@MainActor
struct EditContentTests {
    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf").path
    }

    /// Page Range Options select pages as the upstream app's do.
    @Test func pageRangesWithSubsets() {
        #expect(MarkPageRange().pages(4) == [0, 1, 2, 3])
        #expect(MarkPageRange(all: false, from: 2, to: 9, subset: .even).pages(6) == [1, 3, 5])
        #expect(MarkPageRange(all: true, subset: .odd).pages(5) == [0, 2, 4])
        #expect(MarkPageRange(all: false).pages(4) == [0, 1, 2, 3])
        #expect(MarkPageRange(all: false, from: 1, to: 1).pages(38) == [0])
        #expect(MarkPageRange(all: false, from: 4, to: 2).pages(5).isEmpty)
    }

    /// Backdrop messages name their pages as runs, stopping after eight.
    @Test func pageRuns() {
        #expect(MarksSheet.runs([2]) == "3")
        #expect(MarksSheet.runs([0, 1, 2, 5]) == "1-3, 6")
        #expect(MarksSheet.runs(Array(stride(from: 0, to: 40, by: 2))) == "1, 3, 5, 7, 9, 11, 13, 15, …")
    }

    /// Format text sends only what changed from the paragraph's own look.
    @Test func paragraphFormatSendsChangesOnly() {
        let block = TextBlockInfo(index: 0, rect: EditRect(x0: 0, y0: 0, x1: 100, y1: 12), text: "Hello", reflowText: "Hello", font: "Helvetica", family: .helvetica,
                                  size: 12, bold: false, italic: false, color: EditColor(r: 0, g: 0, b: 0), rotation: 0, rows: 1, invisible: false)
        var p = ParagraphDraft(key: EditPageKey(document: 1, page: 0), block: block)
        #expect(!p.hasChanges)
        #expect(p.format == plainBlockFormat())
        p.look.bold = true
        p.look.size = 14
        let f = p.format
        #expect(f.family == EditFamilyChoice(family: .helvetica, bold: true, italic: false))
        #expect(f.size == 14)
        #expect(f.color == nil)
        p.selection = NSRange(location: 1, length: 3)
        #expect(p.format.rangeStart == 1 && p.format.rangeEnd == 4)
    }

    @Test func numbersReadWithoutTrailingZeros() {
        #expect(FormatTextControls.number(1.2) == "1.2")
        #expect(FormatTextControls.number(100) == "100")
        #expect(FormatTextControls.number(-0.5) == "-0.5")
    }

    @Test func viewRectsScale() {
        let r = EditRect(x0: 10, y0: 20, x1: 110, y1: 70)
        #expect(r.scaled(2) == CGRect(x: 20, y: 40, width: 200, height: 100))
        #expect(EditRect(CGRect(x: 20, y: 40, width: 200, height: 100), scale: 2) == r)
    }

    /// The commands the Edit panel lists are handled.
    @Test func editCommandsAreRegistered() {
        let router = CommandRouter()
        CommandRouter.registerEditContentCommands(router)
        for id in ["edit.text", "edit.edit_text", "edit.link", "edit.attach", "edit.links_from_urls", "edit.remove_links", "edit.bates", "edit.image",
                   "edit.header_footer", "edit.header_footer.update", "edit.header_footer.remove", "edit.watermark", "edit.watermark.update",
                   "edit.watermark.remove", "edit.background", "edit.background.update", "edit.background.remove"] {
            #expect(router.handles(id), "\(id) is not handled")
        }
        #expect(router.toolPanels["edit"] != nil)
        #expect(router.dialogs[EditContent.marksDialog] != nil && router.dialogs[EditContent.linkDialog] != nil)
    }

    /// Typing new text on a page and finishing it adds it through the engine, as one undo step.
    @Test func finishingADraftAddsText() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        let state = EditContentState.shared
        let key = EditPageKey(document: tab.id, page: 0)
        let before = state.addedItems(tab, engine: model.engine, page: 0).count
        state.draft = TextDraft(key: key, index: nil, rect: EditRect(x0: 72, y0: 72, x1: 272, y1: 86.4), text: "Maestro", style: defaultAddedTextStyle())
        state.finishDraft(model)
        #expect(state.draft == nil)
        #expect(state.addedItems(tab, engine: model.engine, page: 0).count == before + 1)
        #expect(tab.summary.undoLabel == "Add text")
        state.clearSelection()
    }

    private func openShowcase() throws -> (AppModel, DocumentTab) {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        return (model, tab)
    }

    /// The view rotation turns page space onto the screen and back, as PageContext does.
    @Test func viewRotationMapsBothWays() throws {
        let size = CGSize(width: 200, height: 100)
        let p = CGPoint(x: 30, y: 10)
        for turns in 0..<4 {
            let t = EditGeometry.transform(turns: turns, size: size)
            let v = p.applying(t)
            let back = EditGeometry.toPage(v, turns: turns, size: size)
            #expect(abs(back.x - p.x) < 1e-9 && abs(back.y - p.y) < 1e-9)
            // The page lands inside the turned view.
            let page = CGRect(origin: .zero, size: size).applying(t)
            let expected = turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
            #expect(abs(page.minX) < 1e-9 && abs(page.minY) < 1e-9 && abs(page.width - expected.width) < 1e-9 && abs(page.height - expected.height) < 1e-9)
        }
        // A quarter turn clockwise puts the top-left corner top-right (PageContext.toView).
        #expect(CGPoint.zero.applying(EditGeometry.transform(turns: 1, size: size)) == CGPoint(x: 100, y: 0))
        let (_, tab) = try openShowcase()
        let ctx = PageContext(tab: tab, page: 0, pointSize: CGSize(width: 100, height: 200), scale: 1, rotation: 1, unrotatedSize: size)
        let viaContext = ctx.toView(CGPoint(x: p.x, y: size.height - p.y))
        #expect(abs(viaContext.x - p.applying(EditGeometry.transform(turns: 1, size: size)).x) < 1e-9)
        #expect(abs(viaContext.y - p.applying(EditGeometry.transform(turns: 1, size: size)).y) < 1e-9)
    }

    /// The rotate knob turns clockwise from where the drag began, snapping to 15° with Shift.
    @Test func rotateKnobDegrees() {
        let c = CGPoint(x: 100, y: 100)
        let up = CGPoint(x: 100, y: 50)
        #expect(abs(EditGeometry.turnDegrees(centre: c, start: up, pointer: CGPoint(x: 150, y: 100), snap: false) - 90) < 1e-9)
        #expect(abs(EditGeometry.turnDegrees(centre: c, start: up, pointer: CGPoint(x: 50, y: 100), snap: false) + 90) < 1e-9)
        #expect(EditGeometry.turnDegrees(centre: c, start: up, pointer: c, snap: false) == 0)
        let near = EditGeometry.turnDegrees(centre: c, start: up, pointer: CGPoint(x: 120, y: 52), snap: true)
        #expect(near.truncatingRemainder(dividingBy: 15) == 0)
        // Above the picture, or below it when there's no room.
        #expect(EditGeometry.rotateKnob(CGRect(x: 0, y: 100, width: 50, height: 50)).knob == CGPoint(x: 25, y: 78))
        #expect(EditGeometry.rotateKnob(CGRect(x: 0, y: 10, width: 50, height: 50)).knob == CGPoint(x: 25, y: 82))
    }

    /// Crop grips trim each side within the picture, keeping 5 %, and the inside moves the box.
    @Test func cropGripsTrimWithinThePicture() {
        let frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        let keep = CGRect(x: 20, y: 10, width: 160, height: 80)
        // Top edge (grip 1): only the top moves.
        #expect(EditGeometry.cropDragged(keep: keep, frame: frame, grip: 1, d: CGSize(width: 50, height: 20)) == CGRect(x: 20, y: 30, width: 160, height: 60))
        // Right edge (grip 3), past the picture: stops at its edge.
        #expect(EditGeometry.cropDragged(keep: keep, frame: frame, grip: 3, d: CGSize(width: 500, height: 0)).maxX == 200)
        // Left edge dragged across: keeps 5 % of the width.
        let thin = EditGeometry.cropDragged(keep: keep, frame: frame, grip: 7, d: CGSize(width: 400, height: 0))
        #expect(abs(thin.width - 10) < 1e-9)
        // The inside moves the box, kept inside the picture.
        #expect(EditGeometry.cropDragged(keep: keep, frame: frame, grip: EditGeometry.cropInside, d: CGSize(width: -100, height: 3)) == CGRect(x: 0, y: 13, width: 160, height: 80))
        // Done: the whole picture removes a crop; an unchanged box is no edit.
        let key = EditPageKey(document: 1, page: 0)
        var s = CropSession(key: key, index: 0, keep: keep, frame: frame, initial: keep, hasCrop: true)
        #expect(s.change == nil)
        s.keep = s.resetKeep
        #expect(s.change == .removeCrop)
        s.keep = CGRect(x: 30, y: 10, width: 100, height: 50)
        #expect(s.change == .crop(rect: EditRect(x0: 30, y0: 10, x1: 130, y1: 60)))
        #expect(CropSession(key: key, index: 0, keep: keep, frame: frame, initial: keep, hasCrop: false).canReset == false)
    }

    /// Header & footer margins follow the units preference and stay in points.
    @Test func headerFooterMarginsFollowUnits() {
        var m = [36.0, 36, 72, 72]
        #expect(abs(MarginUnits.shown(m, 2, .inches) - 1) < 1e-9)
        MarginUnits.set(&m, 0, 25.4, .millimetres)
        #expect(abs(m[0] - 72) < 1e-9)
        MarginUnits.set(&m, 1, 100, .inches)
        #expect(m[1] == MarginUnits.maxPoints)
        MarginUnits.set(&m, 9, 1, .points)
        #expect(m.count == 4)
    }

    /// ⌘C then ⌘V of added text pastes a copy a step away, selected; Cut removes the original.
    @Test func addedContentCopiesAndPastes() throws {
        let (model, tab) = try openShowcase()
        let state = EditContentState.shared
        state.clearSelection()
        let key = EditPageKey(document: tab.id, page: 0)
        model.applyEdit(tab) { try model.engine.addText(document: tab.id, page: 0, rect: EditRect(x0: 72, y0: 300, x1: 272, y1: 314.4), text: "Copy me", style: defaultAddedTextStyle()) }
        let count = state.addedItems(tab, engine: model.engine, page: 0).count
        state.selectedAdded = (key, UInt32(count - 1))
        #expect(state.hasCopyableSelection(tab))
        #expect(state.copySelection(tab, model: model, cut: false))
        #expect(state.canPaste())
        #expect(state.paste(tab, model: model))
        let items = state.addedItems(tab, engine: model.engine, page: 0)
        #expect(items.count == count + 1)
        #expect(items.last?.text == "Copy me")
        #expect(state.selectedAdded?.index == UInt32(count))
        #expect(state.copySelection(tab, model: model, cut: true))
        #expect(state.addedItems(tab, engine: model.engine, page: 0).count == count)
        state.clearSelection()
        forgetCopiedContent()
    }

    /// Format text reads the open paragraph's own size, family and weight for its selection.
    @Test func paragraphSelectionLookIsRead() throws {
        let (model, tab) = try openShowcase()
        let state = EditContentState.shared
        guard let page = (0..<tab.pageCount).first(where: { !state.textBlocks(tab, engine: model.engine, page: $0).filter { !$0.invisible && $0.text.count > 3 }.isEmpty }),
              let block = state.textBlocks(tab, engine: model.engine, page: page).first(where: { !$0.invisible && $0.text.count > 3 }) else { return }
        state.openParagraph(block, key: EditPageKey(document: tab.id, page: page), model: model)
        let sel = try #require(state.paragraph?.selectionLook)
        #expect(sel.size.map { abs($0 - (block.size * 10).rounded() / 10) < 0.05 } ?? false)
        #expect(state.paragraph?.hasChanges == false)
        state.paragraphSelectionChanged(NSRange(location: 0, length: 2), model: model)
        #expect(state.paragraph?.selection == NSRange(location: 0, length: 2))
        #expect(state.paragraph?.hasChanges == false)
        state.cancelParagraph()
    }

    /// Recognize Text… from an image presets the dialog to that page.
    @Test func recognizeTextPresetsThePage() throws {
        let (model, _) = try openShowcase()
        EditContent.recognizeText(model, page: 4)
        let ocr = ConvertProtectState.shared.ocr
        #expect(ocr.pages == .range && ocr.from == 5 && ocr.to == 5)
        model.activeDialog = nil
    }
}
