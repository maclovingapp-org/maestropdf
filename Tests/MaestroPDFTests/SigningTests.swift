import Foundation
import Testing
@testable import MaestroPDF

@MainActor
struct SigningTests {
    @Test func fillToolsRoundTripTheirCommands() {
        for tool in FillTool.allCases {
            #expect(FillTool(command: tool.command) == tool)
            #expect(Symbols.map[tool.icon] != nil, "\(tool.icon) has a symbol")
        }
        #expect(FillTool(command: "sign.fill.signature.change") == nil)
        #expect(FillTool(command: "comment.note") == nil)
        // the upstream app's FILL_TOOLS order.
        #expect(FillTool.allCases.map(\.rawValue) == ["text", "cross", "check", "dot", "line", "date", "signature", "initials"])
    }

    @Test func everyFillSignCommandIsHandled() {
        let model = AppModel()
        let ids = ["sign.fill.text", "sign.fill.check", "sign.fill.cross", "sign.fill.dot", "sign.fill.line", "sign.fill.date",
                   "sign.fill.signature", "sign.fill.initials", "sign.fill.signature.change", "sign.fill.initials.change",
                   "sign.fill.signature.remove", "sign.fill.initials.remove", "sign.digital", "sign.certify", "sign.certify_invisible",
                   "sign.validate", "sign.panel"]
        for id in ids { #expect(model.router.handles(id), "\(id)") }
        #expect(model.router.toolPanels["fill_sign"] != nil)
        #expect(model.router.rightPanels[.signatures] != nil)
    }

    @Test func initialsStartFromTheAuthorsName() {
        #expect(SignatureDraft(initials: true, name: "Ada King Lovelace").text == "AKL")
        #expect(SignatureDraft(initials: false, name: "  Ada Lovelace ").text == "Ada Lovelace")
    }

    @Test func undoTakesBackTheLastVisibleStroke() {
        var d = SignatureDraft(initials: false, name: "")
        d.mode = .draw
        let none = d.undoStroke()
        #expect(!none)
        d.strokes = [[CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.2, y: 0.2)], [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.4, y: 0.4)], [CGPoint(x: 0.5, y: 0.5)], []]
        let first = d.undoStroke()
        #expect(first)
        #expect(d.strokes.count == 1)
        #expect(d.ready(maxChars: 100))
        let second = d.undoStroke()
        #expect(second)
        #expect(!d.ready(maxChars: 100))
    }

    @Test func typedSignaturesAreReadyWithinTheLimit() {
        var d = SignatureDraft(initials: false, name: "")
        #expect(!d.ready(maxChars: 5))
        d.text = "Ada"
        #expect(d.ready(maxChars: 5))
        d.text = "Ada Lovelace"
        #expect(!d.ready(maxChars: 5))
        #expect(d.saved == .typed("Ada Lovelace"))
    }

    @Test func savedSignaturesSurviveEncoding() throws {
        for saved: SavedSignature in [.typed("Ada"), .drawn([[CGPoint(x: 0, y: 0.1), CGPoint(x: 1, y: 0.2)]]), .image(png: Data([1, 2, 3]), width: 3, height: 1)] {
            let data = try JSONEncoder().encode(saved)
            #expect(try JSONDecoder().decode(SavedSignature.self, from: data) == saved)
        }
        #expect(SavedSignature.drawn([[CGPoint(x: 0.5, y: 0.25)]]).flatStrokes == [[0.5, 0.25]])
    }

    @Test func keyUsageNamesTheBits() {
        #expect(CertificateViewerSheet.keyUsage(0b11) == "Digital Signature, Non-Repudiation")
        #expect(CertificateViewerSheet.keyUsage(0) == "None")
    }

    @Test func signRequestCarriesTheGraphic() {
        var d = SignDraft(tab: 1, page: 2, rect: [1, 2, 3, 4], field: nil, certify: 2, step: .signAs)
        d.reason = "Approved"
        let r = SigningCommands.request(from: d, entry: nil, graphic: .typed("Ada"))
        #expect(r.graphic == "typed")
        #expect(r.graphicText == "Ada")
        #expect(r.page == 2 && r.certify == 2 && r.reason == "Approved")
        #expect(SigningCommands.request(from: d, entry: nil, graphic: nil).graphic == "name")
    }

    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    private func openShowcase() throws -> (AppModel, DocumentTab) {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        return (model, tab)
    }

    /// The hotbar's text controls restyle the selected Fill & Sign text, and only that (upstream
    /// `selected_fill_text`): a mark or nothing selected leaves the document alone.
    @Test func textControlsRestyleTheSelectedFillText() throws {
        let (model, tab) = try openShowcase()
        model.applyEdit(tab) { try model.engine.fillAddText(document: tab.id, page: 0, x: 120, y: 120, text: "Hi", look: model.engine.fillDefaultLook(), author: "T") }
        let comments = CommentsStore.shared.state(tab)
        #expect(SigningHotbar.selectedFillText(model) == nil)
        #expect(!SigningHotbar.restyleSelected(model) { $0.size = 20 })

        SigningCommands.selectNewest(on: 0, in: tab, model: model)
        let selected = try #require(SigningHotbar.selectedFillText(model))
        #expect(selected.key == comments.selected)
        #expect(comments.reveal)
        let before = tab.revision
        #expect(SigningHotbar.restyleSelected(model) { $0.size = 20; $0.borderWidth = 1; $0.borderShape = "oval" })
        #expect(tab.revision != before)
        let look = try #require(SigningHotbar.selectedFillText(model)?.look)
        #expect(abs(look.size - 20) < 0.01 && abs(look.borderWidth - 1) < 0.01 && look.borderShape == "oval")
        #expect(tab.summary.undoLabel != nil)

        model.applyEdit(tab) { try model.engine.fillAddMark(document: tab.id, page: 0, x: 300, y: 300, mark: "check", author: "T") }
        SigningCommands.selectNewest(on: 0, in: tab, model: model)
        #expect(comments.selected != selected.key)
        #expect(SigningHotbar.selectedFillText(model) == nil, "a mark has no text to restyle")
        CommentsStore.shared.forget(tab.id)
    }

    /// View signed version opens one tab per signed revision, with its notice, and forgets it
    /// when the tab closes.
    @Test func signedVersionTabsCarryTheirNotice() throws {
        let (model, tab) = try openShowcase()
        let state = SigningState.shared
        let snap = SignedSnapshot(from: "showcase.pdf", revision: 2, signedLen: 10)
        #expect(snap.message.contains("signed version of “showcase.pdf” (revision 2)"))
        #expect(SigningCommands.snapshotNotice(model: model, tab: tab) == nil)
        state.snapshots[tab.id] = snap
        #expect(SigningCommands.snapshotNotice(model: model, tab: tab) != nil)
        #expect(NoticeRegistry.providers.contains { $0.key == "signed_version" && $0.priority < 30 })
        model.close(tab.id)
        #expect(state.snapshots[tab.id] == nil)
    }

    @Test func signatureButtonsWrapWhenNarrow() {
        let sizes = [CGSize(width: 150, height: 20), CGSize(width: 120, height: 20), CGSize(width: 110, height: 22), CGSize(width: 130, height: 20)]
        let wide = SignatureButtonFlow.rows(width: 600, sizes: sizes, spacing: 6)
        #expect(wide.map(\.items) == [[0, 1, 2, 3]])
        let narrow = SignatureButtonFlow.rows(width: 280, sizes: sizes, spacing: 6)
        #expect(narrow.map(\.items) == [[0, 1], [2, 3]])
        #expect(narrow[1].height == 22)
        // A button wider than the line still gets one of its own.
        #expect(SignatureButtonFlow.rows(width: 100, sizes: sizes, spacing: 6).count == 4)
    }

    /// The text controls' Colour and Border colour buttons show their colours (upstream
    /// `quick_bar_colour`, `border_colour_button`); "Same as text" shows the text's.
    @Test func textControlsShowColourSwatches() throws {
        let (model, tab) = try openShowcase()
        defer { CommentsStore.shared.forget(tab.id) }
        let state = SigningState.shared
        let saved = (state.borderWidth, state.borderColor, state.borderShape)
        defer { (state.borderWidth, state.borderColor, state.borderShape) = saved }
        model.quickTool = .fill(FillTool.text.rawValue)
        let text = try #require(SigningHotbar.swatchColor(state.textColor))
        #expect(SigningHotbar.items(model).first { $0.id == "fill.colour" }?.swatch == text)

        state.borderWidth = 1
        state.borderColor = nil
        #expect(SigningHotbar.items(model).first { $0.id == "fill.border_colour" }?.swatch == text)
        let blue = [0.0, 0.47, 0.84]
        state.borderColor = blue
        #expect(SigningHotbar.items(model).first { $0.id == "fill.border_colour" }?.swatch == SigningHotbar.swatchColor(blue))
        #expect(SigningHotbar.swatchColor([1, 0]) == nil)

        // The selected text's own colour when its border follows it.
        var look = model.engine.fillDefaultLook()
        look.red = 0.89; look.green = 0.13; look.blue = 0.13
        look.borderWidth = 1
        model.applyEdit(tab) { try model.engine.fillAddText(document: tab.id, page: 0, x: 140, y: 140, text: "Red", look: look, author: "T") }
        SigningCommands.selectNewest(on: 0, in: tab, model: model)
        let selected = try #require(SigningHotbar.selectedFillText(model))
        let own = SigningHotbar.BorderLook(width: 1, color: nil, shape: "rectangle")
        let shown = SigningHotbar.borderSwatch(border: own, selected: selected, textColor: [0, 0, 0])
        #expect(zip(shown, [0.89, 0.13, 0.13]).allSatisfy { abs($0 - $1) < 0.01 }, "\(shown)")
    }

    /// Undo, Redo and Revert (`r.onHistoryStep`): a signature drag goes; text being typed stays
    /// unless its page went with the step.
    @Test func historyStepsResetFillSignState() throws {
        let (model, tab) = try openShowcase()
        defer { CommentsStore.shared.forget(tab.id) }
        let state = SigningState.shared
        defer { state.typeBox = nil; state.signDrag = nil }
        model.applyEdit(tab) { try model.engine.fillAddText(document: tab.id, page: 0, x: 120, y: 120, text: "Hi", look: model.engine.fillDefaultLook(), author: "T") }
        SigningCommands.selectNewest(on: 0, in: tab, model: model)
        state.typeBox = FillTypeBox(tab: tab.id, page: 0, click: CGPoint(x: 50, y: 50), origin: CGPoint(x: 50, y: 40), text: "typing", look: model.engine.fillDefaultLook())
        state.signDrag = (tab.id, 0, CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 40))
        // Undo as the shell runs it (the Home area's app.undo handler skips the hooks for now).
        model.applyEdit(tab) { try model.engine.undo(document: tab.id) }
        model.router.historyHandlers.forEach { $0(tab) }
        #expect(state.signDrag == nil)
        #expect(state.typeBox?.text == "typing")
        #expect(CommentsStore.shared.state(tab).selected == nil, "the selected Fill & Sign text is let go")

        state.typeBox = FillTypeBox(tab: tab.id, page: tab.pageCount + 3, click: .zero, origin: .zero, text: "gone", look: model.engine.fillDefaultLook())
        model.run("file.revert")
        #expect(state.typeBox == nil)

        // Another document's are left alone.
        state.signDrag = (tab.id &+ 1000, 0, .zero, .zero)
        state.historyStepped(tab)
        #expect(state.signDrag != nil)
    }
}
