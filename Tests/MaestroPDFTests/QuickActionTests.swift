import AppKit
import Testing
@testable import MaestroPDF

/// Home's quick actions (Split, Compress, Sign), the Recent file menu's actions, and the merge
/// offer when several PDFs are opened at once (owner request, 2026-11-21).
@MainActor
struct QuickActionTests {
    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized
    }

    /// Copies of the fixture under distinct names, in a fresh temporary folder.
    private func copies(_ names: [String]) throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try names.map { name in
            let url = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: url)
            return url
        }
    }

    /// Wait (up to 10 s) for `condition` while the main actor keeps running.
    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func choosingSeveralPDFsOffersToMerge() throws {
        let model = AppModel()
        model.activate(nil)
        let urls = try copies(["a.pdf", "b.pdf"])
        model.openOrOfferMerge(urls)
        #expect(model.mergeOffer == urls)
        #expect(model.tabs.isEmpty)
    }

    @Test func onePDFOrMixedFilesOpenWithoutAsking() throws {
        let model = AppModel()
        let urls = try copies(["one.pdf", "two.pdf"])
        model.openOrOfferMerge([urls[0]])
        #expect(model.mergeOffer.isEmpty)
        let text = urls[0].deletingLastPathComponent().appendingPathComponent("notes.txt")
        try "Notes".write(to: text, atomically: true, encoding: .utf8)
        model.openOrOfferMerge([urls[1], text])
        #expect(model.mergeOffer.isEmpty)
    }

    @Test func noOfferWhileTheMergePageIsShowing() throws {
        let model = AppModel()
        model.openCombineTab()
        model.openOrOfferMerge(try copies(["c.pdf", "d.pdf"]))
        #expect(model.mergeOffer.isEmpty)
        model.closeCombineTab()
    }

    @Test func openThenRunsTheActionOnceTheFileIsShowing() async throws {
        let model = AppModel()
        let url = try copies(["split-me.pdf"])[0]
        var ran: UInt64?
        model.open(url: url) { ran = $0.activeTabID }
        await wait { ran != nil }
        let tab = try #require(model.tabs.first { $0.url?.standardizedFileURL == url.standardizedFileURL })
        #expect(ran == tab.id)

        // Already open: switch to its tab and run straight away.
        model.activate(nil)
        var again = false
        model.open(url: url) { again = $0.activeTabID == tab.id }
        #expect(again)
    }

    @Test func splitAndCompressOpenTheirDialogs() async throws {
        let model = AppModel()
        let url = try copies(["tools.pdf"])[0]
        var done = false
        model.open(url: url) { $0.run("page.split"); done = true }
        await wait { done }
        #expect(model.activeDialog == OrganizeDialog.split)
        model.activeDialog = nil
        model.open(url: url) { $0.run("optimize.reduce") }
        #expect(model.activeDialog == CPDialog.reduce)
        model.activeDialog = nil
    }

    @Test func signGoesToESignWithTheSignatureTool() async throws {
        let model = AppModel()
        let url = try copies(["sign-me.pdf"])[0]
        var done = false
        model.open(url: url) { $0.startSigning(); done = true }
        await wait { done }
        #expect(model.mode == .sign)
        #expect(model.leftPanel == .tool("fill_sign"))
        #expect(SigningState.shared.lastTool == .signature)
        // With no saved signature the pad opens to make one first.
        if SigningState.shared.signature == nil { #expect(model.activeDialog == SigningCommands.padDialog) }
        model.activeDialog = nil
    }

    @Test func homeQuickActionLabelsAndCommandsExist() {
        let model = AppModel()
        for id in ["page.split", "optimize.reduce", "sign.fill.signature", "page.combine"] {
            #expect(model.commands.contains { $0.id == id }, "missing \(id)")
        }
    }
}
