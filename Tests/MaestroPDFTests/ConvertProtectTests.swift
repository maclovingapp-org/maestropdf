import Foundation
import Testing
@testable import MaestroPDF

@MainActor
struct ConvertProtectTests {
    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    @Test func pageRangesSelectLikeupstream() {
        var r = PageRangeDraft()
        #expect(r.pages(count: 3) == [0, 1, 2])
        r.all = false
        r.from = 2
        r.to = 9
        #expect(r.pages(count: 4) == [1, 2, 3])
        r.subset = .even
        #expect(r.pages(count: 4) == [1, 3])
        r.subset = .odd
        #expect(r.pages(count: 4) == [2])
        r.from = 5
        #expect(r.pages(count: 4).isEmpty)
    }

    @Test func ocrPagesFollowTheChoice() {
        var d = OcrDraft()
        #expect(d.pageList(current: 4).isEmpty, "empty = all pages")
        d.pages = .current
        #expect(d.pageList(current: 4) == [4])
        d.pages = .range
        d.from = 2
        d.to = 3
        #expect(d.pageList(current: 0) == [1, 2])
    }

    @Test func redactOverlayTextFollowsTheChoice() {
        var p = RedactPrefs()
        p.overlay = "SECRET"
        #expect(p.overlayText.isEmpty, "no overlay unless asked for")
        p.useOverlay = true
        #expect(p.overlayText == "SECRET")
        p.useCode = true
        p.codes = [redactionCodeSets()[0].codes[0]]
        #expect(!p.overlayText.isEmpty && p.overlayText != "SECRET")
        #expect(p.look.fill == [0, 0, 0])
    }

    @Test func secureEditsGoThroughTheBridge() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        #expect(model.router.handles("protect.password"))
        #expect(model.router.handles("redact.apply"))
        #expect(model.router.handles("export.docx"))
        model.run("redact.apply")
        #expect(model.toasts.last?.message == "There are no redaction marks to apply")
        model.run("protect.password")
        #expect(model.activeDialog == CPDialog.protect)
        var o = protectDefaults()
        o.password = "pw"
        o.confirm = "pw"
        CP.state.protect = o
        #expect(CP.edit(model) { engine, id in try engine.protect(document: id, options: o) })
        #expect(tab.isDirty)
        let info = try model.engine.securityInfo(document: tab.id)
        #expect(info.secured && info.pending)
    }

    @Test func bridgeErrorsReadAsSentences() {
        #expect(BridgeError.Edit(message: "No.").bridgeMessage == "No.")
        #expect(BridgeError.WrongPassword.bridgeMessage == "The password is not correct.")
    }
}
