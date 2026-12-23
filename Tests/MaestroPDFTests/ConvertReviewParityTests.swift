import CoreGraphics
import Foundation
import Testing
@testable import MaestroPDF

/// The ConvertReview parity follow-ups: redact a selection made first, the redaction hover
/// fill's hit test, the Correct recognized text screen's model, and script messages.
@MainActor
struct ConvertReviewParityTests {
    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    @Test func redactMarksATextSelectionMadeFirst() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        let run = try model.engine.textRun(document: tab.id, page: 0, anchor: 0, head: 3)
        #expect(!run.quads.isEmpty)
        ReadingStore.state(for: tab).selection = TextSelection(page: 0, span: .run(anchor: 0, head: 3), quads: run.quads)
        model.run("redact.mark")
        #expect(model.quickTool == .redact)
        #expect(try model.engine.redactionMarkCount(document: tab.id) == 1)
        // upstream clears the selection once it is marked.
        #expect(ReadingStore.state(for: tab).selection == nil)
        // The mark is listed for the hover fill, over the selected text.
        let areas = try model.engine.redactionHoverAreas(document: tab.id, page: 0)
        let found = areas.first { $0.redaction }
        let mark = try #require(found)
        let rects = RedactGeometry.rects(mark.rects)
        let first = try #require(run.rects.first)
        let center = CGPoint(x: CGFloat(first.x0 + first.x1) / 2, y: CGFloat(first.y0 + first.y1) / 2)
        #expect(RedactHoverStyle.top(areas, at: center)?.redaction == true)
        #expect(rects.contains { $0.insetBy(dx: -3, dy: -3).contains(center) })
        // Without a selection the tool is only chosen.
        ReadingStore.state(for: tab).selection = nil
        model.run("redact.mark")
        #expect(try model.engine.redactionMarkCount(document: tab.id) == 1)
    }

    @Test func aTextDragPreviewsTheLinesItWouldMark() throws {
        let engine = Engine()
        let doc = try engine.openFile(path: fixture, password: nil)
        let layout = try engine.pageTextLayout(document: doc.id, page: 0)
        let line = try #require(layout.lines.first)
        let y = (line.y0 + line.y1) / 2
        let flat = try engine.redactDragPreview(document: doc.id, page: 0, start: [line.x0 + 1, y], end: [line.x1 - 1, y])
        let rects = RedactGeometry.rects(flat)
        #expect(!rects.isEmpty && rects.allSatisfy { $0.width > 0 && $0.height > 0 })
        #expect(try engine.redactDragPreview(document: doc.id, page: 0, start: [-40, -40], end: [-5, -5]).isEmpty)
    }

    @Test func theTopCommentDecidesTheHoverFill() {
        let mark = RedactHoverArea(redaction: true, rects: [10, 10, 50, 20])
        let note = RedactHoverArea(redaction: false, rects: [30, 15, 10, 10])
        #expect(RedactHoverStyle.top([mark], at: CGPoint(x: 12, y: 12))?.redaction == true)
        #expect(RedactHoverStyle.top([mark], at: CGPoint(x: 8, y: 8))?.redaction == true, "3 points of slack")
        #expect(RedactHoverStyle.top([mark], at: CGPoint(x: 100, y: 100)) == nil)
        // A comment drawn above the mark is the one under the pointer: no fill.
        #expect(RedactHoverStyle.top([mark, note], at: CGPoint(x: 33, y: 18))?.redaction == false)
        #expect(RedactGeometry.rects([1, 2, 3, 4, 5]).count == 1, "a partial run is dropped")
    }

    private func word(_ text: String, _ conf: Float, removed: Bool = false) -> OcrReviewWord {
        OcrReviewWord(text: text, confidence: conf, source: "ocrs", rect: [0, 0, 10, 10], quad: [0, 0, 10, 0, 10, 10, 0, 10],
                      removed: removed, verified: false, wordVerified: false, corrected: false, uncertain: conf < 70, suspect: conf < 70)
    }

    private func snapshot(_ pages: [OcrReviewPage], words: UInt32) -> OcrReviewSnapshot {
        OcrReviewSnapshot(pages: pages, wordCount: words, suspectCount: 0, verifiedPercent: 0, message: "", failed: false, canUndo: false,
                          rereading: false, editable: false, language: "en")
    }

    @Test func theReviewModelFollowsPagesAndWords() {
        let pages = [
            OcrReviewPage(page: 2, skipped: nil, verified: false, applied: false, words: [word("one", 95), word("tow", 40)]),
            OcrReviewPage(page: 5, skipped: nil, verified: false, applied: false, words: [word("three", 80)]),
        ]
        let review = OcrReviewModel(id: 1, document: 1, snapshot: snapshot(pages, words: 3))
        #expect(review.page?.page == 2)
        #expect(review.word(OcrWordKey(page: 2, word: 1))?.text == "tow")
        #expect(review.word(OcrWordKey(page: 3, word: 0)) == nil)
        review.selected = OcrWordKey(page: 2, word: 1)
        review.region = CGRect(x: 1, y: 1, width: 5, height: 5)
        // Another page drops the selection there and the drawn region.
        review.showPage(1)
        #expect(review.current == 1 && review.selected == nil && review.region == nil)
        review.showPage(9)
        #expect(review.current == 1)
        #expect(review.canAccept)
        // Nothing left, but a page was applied: Accept still finishes the review.
        let applied = [OcrReviewPage(page: 2, skipped: nil, verified: false, applied: true, words: [])]
        #expect(OcrReviewModel(id: 2, document: 1, snapshot: snapshot(applied, words: 0)).canAccept)
        #expect(!OcrReviewModel(id: 3, document: 1, snapshot: snapshot([], words: 0)).canAccept)
        #expect(OcrPane.pages.next == .source && OcrPane.inspector.next == .pages)
    }

    @Test func scriptMessagesKeepTheirTitleAndIcon() {
        #expect(toastKind(.status) == .status && toastKind(.error) == .error)
        #expect(Toast.Kind.warning.symbol == "exclamationmark.triangle.fill" && Toast.Kind.plain.symbol == nil)
        #expect(Toast.Kind.inferred(from: "Couldn’t save report.pdf: disk full") == .warning)
        #expect(Toast.Kind.inferred(from: "Saved report.pdf") == .plain)
    }

    @Test func correctRecognizedTextIsAWorkspace() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        #expect(model.router.workspaces[OcrVerify.key] != nil)
        #expect(model.router.dialogs["cp.ocr.review"] == nil, "no longer a sheet")
        model.run("ocr.correct")
        #expect(model.workspaceOverride == "ocr-verify")
        #expect(model.activeDialog == nil)
        OcrVerify.close(model)
        #expect(model.workspaceOverride == nil)
        // Closing leaves another area's override alone.
        model.workspaceOverride = "something-else"
        OcrVerify.close(model)
        #expect(model.workspaceOverride == "something-else")
    }

    @Test func longJobsAndTheCameraBarAreDocumentOverlays() {
        let model = AppModel()
        let keys = model.router.documentOverlays.map(\.key)
        #expect(keys.contains("convert-progress"))
        #expect(keys.contains("camera-bar"))
        #expect(!NoticeRegistry.providers.contains { $0.key == "convert-progress" }, "not a notice bar any more")
    }

    @Test func theProgressCardFollowsupstream() {
        #expect(JobProgressCard.width(area: 1200) == 340)
        #expect(JobProgressCard.width(area: 300) == 236)
        #expect(JobProgressCard.width(area: 100) == 160)
        #expect(JobProgressCard.percent(0.424) == "42%")
        #expect(JobProgressCard.percent(1.7) == "100%")
        #expect(JobProgressCard.percent(.nan) == "0%")
        func job(_ kind: ConvertProtectState.JobKind, cancelling: Bool = false) -> ConvertProtectState.RunningJob {
            .init(id: 1, kind: kind, status: JobStatus(label: "Optimizing…", fraction: 0.5, done: 1, total: 2, cancelling: cancelling, finished: false, message: nil, failed: false))
        }
        #expect(JobProgressCard.cancellable(job(.optimize)))
        #expect(JobProgressCard.cancellable(job(.ocr)))
        #expect(!JobProgressCard.cancellable(job(.optimize, cancelling: true)))
        #expect(!JobProgressCard.cancellable(job(.export)))
    }
}
