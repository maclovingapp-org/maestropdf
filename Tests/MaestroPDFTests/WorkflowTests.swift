import AppKit
import CoreSpotlight
import Testing
@testable import MaestroPDF

/// Undo on toasts, save summaries, Rename / Move To, ⌘K page jump and recent tools, per-file
/// view memory, the Dock menu, Spotlight, Email, the flatten suggestion and tab drops
/// (owner request, 2026-11-21).
@MainActor
struct WorkflowTests {
    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized
    }

    private func copies(_ names: [String]) throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try names.map { name in
            let url = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: url)
            return url
        }
    }

    private func memory() -> SessionMemory {
        SessionMemory(defaults: UserDefaults(suiteName: "maestro-tests-\(UUID().uuidString)")!)
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// A tab on a fresh copy of the showcase, already active.
    private func openTab(_ model: AppModel, name: String = "doc.pdf") throws -> (DocumentTab, URL) {
        let url = try copies([name])[0]
        let summary = try model.engine.openFile(path: url.path, password: nil)
        let tab = DocumentTab(summary: summary, url: url, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        return (tab, url)
    }

    // MARK: Undo on toasts and save summaries

    @Test func anEditIsCountedAndItsToastOffersUndo() throws {
        let model = AppModel()
        let (tab, _) = try openTab(model)
        #expect(tab.changesSinceSave.isEmpty)
        model.applyEdit(tab) { try model.engine.rotatePages(document: tab.id, pages: [0], degrees: 90) }
        #expect(tab.changesSinceSave.count == 1)
        model.toast("Rotated 1 page")
        let undo = try #require(model.toasts.last?.actions.first)
        #expect(undo.title == "Undo")
        undo.perform()
        #expect(tab.summary.undoDepth == 0)
        #expect(tab.changesSinceSave.isEmpty)
        // A warning never offers Undo.
        model.applyEdit(tab) { try model.engine.rotatePages(document: tab.id, pages: [0], degrees: 90) }
        model.toast("Couldn’t do that")
        #expect(model.toasts.last?.actions.isEmpty == true)
    }

    @Test func savingSaysWhatChanged() throws {
        let model = AppModel()
        let (tab, url) = try openTab(model)
        model.applyEdit(tab) { try model.engine.rotatePages(document: tab.id, pages: [0], degrees: 90) }
        model.applyEdit(tab) { try model.engine.rotatePages(document: tab.id, pages: [1], degrees: 90) }
        let label = try #require(tab.summary.undoLabel)
        #expect(model.save(tab))
        let toast = try #require(model.toasts.last)
        #expect(toast.title == "Saved \(url.lastPathComponent)")
        #expect(toast.message == "\(label) ×2")
        #expect(tab.changesSinceSave.isEmpty)
    }

    @Test func saveSummaryCountsRepeatsAndShortensLongLists() {
        #expect(AppModel.saveSummary([]) == nil)
        #expect(AppModel.saveSummary(["", ""]) == nil)
        #expect(AppModel.saveSummary(["Rotate", "Add comment", "Rotate"]) == ["Rotate ×2", "Add comment"].formatted(.list(type: .and)))
        #expect(AppModel.saveSummary(["a", "b", "c", "d", "e", "f"]) == ["a", "b", "c", "d", "2 more"].formatted(.list(type: .and)))
    }

    // MARK: Rename and Move To

    @Test func renamingMovesTheFileAndKeepsTheDocument() throws {
        let model = AppModel()
        let (tab, url) = try openTab(model, name: "before.pdf")
        model.applyEdit(tab) { try model.engine.rotatePages(document: tab.id, pages: [0], degrees: 90) }
        let target = url.deletingLastPathComponent().appendingPathComponent("after.pdf")
        #expect(model.relocateFile(tab, to: target))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(tab.url == target)
        #expect(tab.title == "after.pdf")
        #expect(tab.isDirty)
        #expect(tab.summary.undoDepth == 1)

        // Never replaces another file.
        let other = try copies(["taken.pdf"])[0]
        #expect(!model.relocateFile(tab, to: other))
        #expect(tab.url == target)
    }

    @Test func typedNamesAreCleaned() {
        #expect(AppModel.cleanFileName("  Report  ") == "Report")
        #expect(AppModel.cleanFileName("Report.pdf") == "Report")
        #expect(AppModel.cleanFileName("a/b") == nil)
        #expect(AppModel.cleanFileName("a:b") == nil)
        #expect(AppModel.cleanFileName(".hidden") == nil)
        #expect(AppModel.cleanFileName("   ") == nil)
    }

    // MARK: ⌘K

    @Test func pageNumbersJumpToPages() {
        #expect(PageJump.page(in: "12", count: 13) == 12)
        #expect(PageJump.page(in: "p12", count: 13) == 12)
        #expect(PageJump.page(in: "p. 3", count: 13) == 3)
        #expect(PageJump.page(in: "Page 1", count: 13) == 1)
        #expect(PageJump.page(in: "14", count: 13) == nil)
        #expect(PageJump.page(in: "0", count: 13) == nil)
        #expect(PageJump.page(in: "print", count: 13) == nil)
        #expect(PageJump.page(in: "2", count: 0) == nil)
    }

    @Test func recentToolsKeepTheLastThree() {
        let model = AppModel()
        model.recentTools = []
        for id in ["compress", "combine", "protect", "compress", "redact"] { model.selectTool(id) }
        #expect(model.recentTools == ["redact", "compress", "protect"])
        model.noteToolUsed("not-a-tool")
        #expect(model.recentTools == ["redact", "compress", "protect"])
    }

    // MARK: View memory

    @Test func viewMemoryMergesAndRestores() async throws {
        let m = memory()
        m.remember([SessionMemory.FileView(path: "/x.pdf", page: 2, zoom: 1.5, fit: "none", layout: "single", panel: "bookmarks")])
        m.remember(pages: [(path: "/x.pdf", page: 4)])
        let view = try #require(m.view(for: "/x.pdf"))
        #expect(view.page == 4 && view.zoom == 1.5 && view.fit == "none" && view.layout == "single" && view.panel == "bookmarks")

        let model = AppModel()
        model.memory = memory()
        let url = try copies(["view.pdf"])[0]
        model.memory.remember([SessionMemory.FileView(path: url.path, page: 3, zoom: 2, fit: "none", layout: "single", panel: "bookmarks")])
        model.open(url: url)
        await wait { model.tabs.contains { $0.url == url } }
        let tab = try #require(model.tabs.first { $0.url == url })
        #expect(tab.currentPage == 3)
        #expect(tab.zoom == 2)
        #expect(tab.fit == ZoomFit.none)
        #expect(tab.layout == .single)
        #expect(model.rightPanel == .bookmarks)

        // And it is written back as it is now.
        tab.zoom = 1.25
        model.rightPanel = nil
        model.rememberSession()
        #expect(model.memory.view(for: url.path)?.zoom == 1.25)
        #expect(model.memory.view(for: url.path)?.panel == SessionMemory.noPanel)
    }

    // MARK: Dock, Spotlight, Email

    @Test func dockMenuListsRecentFilesAndJobs() throws {
        let model = AppModel()
        let url = try copies(["dock.pdf"])[0]
        model.recentFiles = [RecentFile(name: "dock.pdf", path: url.path, pages: 13, size: 1),
                             RecentFile(name: "gone.pdf", path: "/nowhere/gone.pdf", pages: 1, size: 1)]
        let titles = DockMenu.make(model).items.map(\.title)
        #expect(titles == ["dock.pdf", "", "Merge PDFs…", "Split PDF…"])
    }

    @Test func spotlightItemsDescribeRecentFiles() throws {
        let file = RecentFile(name: "Report.pdf", path: "/Users/someone/Report.pdf", pages: 3, size: 10)
        let item = try #require(SpotlightRecents.items([file]).first)
        #expect(item.uniqueIdentifier == file.path)
        #expect(item.domainIdentifier == SpotlightRecents.domain)
        #expect(item.attributeSet.title == "Report.pdf")
        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: file.path]
        #expect(SpotlightRecents.path(from: activity) == file.path)
        #expect(SpotlightRecents.path(from: NSUserActivity(activityType: "other")) == nil)
    }

    @Test func emailCopiesAreWrittenUnderTheDocumentName() throws {
        let url = try EmailDocument.write(Data("%PDF".utf8), name: "Quarterly: Q3")
        #expect(url.lastPathComponent == "Quarterly- Q3.pdf")
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Flatten suggestion

    @Test func signingSuggestsFlattening() throws {
        let model = AppModel()
        let (tab, _) = try openTab(model)
        func shown() -> Bool { NoticeRegistry.providers.first { $0.key == "suggest-flatten" }?.make(model, tab) != nil }
        model.applyEdit(tab) { try model.engine.fillAddMark(document: tab.id, page: 0, x: 100, y: 100, mark: "check", author: "Test") }
        #expect(tab.summary.annotationCount > 0)
        #expect(!shown())
        Suggestions.shared.signed.insert(tab.id)
        #expect(shown())
        Suggestions.shared.dismiss("flatten", tab)
        #expect(!shown())
        Suggestions.shared.forget(tab.id)
    }

    // MARK: Tab drops

    @Test func droppingATabOnAnotherMergesOrMoves() throws {
        let model = AppModel()
        let (a, _) = try openTab(model, name: "a.pdf")
        let (b, _) = try openTab(model, name: "b.pdf")
        let (c, _) = try openTab(model, name: "c.pdf")
        #expect(TabDragItem(id: b.id).id == b.id)

        model.moveTab(TabDropOffer(dragged: c.id, target: a.id))
        #expect(model.tabs.map(\.id) == [c.id, a.id, b.id])
        #expect(model.activeTabID == c.id)

        model.home.combine.clear()
        model.mergeTabs(TabDropOffer(dragged: b.id, target: a.id))
        #expect(model.combineShowing)
        #expect(model.home.combine.rows.map(\.name) == ["a.pdf", "b.pdf"])
        model.closeCombineTab()
    }

    // MARK: Dark pages

    @Test func darkPagesIsASettingAndAViewCommand() {
        let model = AppModel()
        let before = Preferences.shared.darkPages
        model.run("view.dark_pages")
        #expect(Preferences.shared.darkPages == !before)
        model.run("view.dark_pages")
        #expect(Preferences.shared.darkPages == before)
        #expect(model.commands.contains { $0.id == "view.dark_pages" && $0.menu == "View" })
    }

    // MARK: UI standard fixes (audit of 2026-11-21)

    @Test func renameIsCheckedWhileTyping() throws {
        let urls = try copies(["one.pdf", "two.pdf"])
        let one = urls[0]
        #expect(AppModel.renameTarget("three", original: one).url?.lastPathComponent == "three.pdf")
        #expect(AppModel.renameTarget("one", original: one).url == one.deletingLastPathComponent().appendingPathComponent("one.pdf"))
        let taken = AppModel.renameTarget("two", original: one)
        #expect(taken.url == nil)
        #expect(taken.problem == "“two.pdf” already exists in this folder.")
        #expect(AppModel.renameTarget(".x", original: one).problem == AppModel.renameHint)
        #expect(AppModel.renameTarget("a/b", original: one).problem == AppModel.renameHint)
    }

    @Test func toastsWithButtonsWaitWhileHeld() async throws {
        let model = AppModel()
        model.toast("Saved", actions: [Toast.Action(title: "Show in Finder") {}])
        let id = try #require(model.toasts.last?.id)
        model.holdToast(id, true)
        #expect(model.heldToasts.contains(id))
        model.holdToast(id, false)
        #expect(!model.heldToasts.contains(id))
    }

    @Test func lastSessionNamesAreAList() {
        let urls = ["a", "b", "c", "d", "e"].map { URL(fileURLWithPath: "/x/\($0).pdf") }
        #expect(LastSessionBar.names(Array(urls.prefix(2))) == ["a.pdf", "b.pdf"].formatted(.list(type: .and)))
        #expect(LastSessionBar.names(urls) == ["a.pdf", "b.pdf", "c.pdf", "2 more"].formatted(.list(type: .and)))
    }

    @Test func testsNeverUseTheRealSettings() {
        #expect(AppModel.isTesting)
        #expect(AppModel.storage !== UserDefaults.standard)
    }
}
