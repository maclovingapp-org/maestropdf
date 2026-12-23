import AppKit
import Testing
@testable import MaestroPDF

/// Session memory, timely suggestions, ⌘K synonyms and result toasts (owner request, 2026-11-21).
@MainActor
struct SuggestionTests {
    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized
    }

    private func copies(_ names: [String]) throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("suggest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try names.map { name in
            let url = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: url)
            return url
        }
    }

    /// A private defaults suite, so tests never touch the app's real settings.
    private func memory() -> SessionMemory {
        let name = "maestro-tests-\(UUID().uuidString)"
        return SessionMemory(defaults: UserDefaults(suiteName: name)!)
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Session memory

    @Test func memoryKeepsFilesAndPages() {
        let m = memory()
        #expect(m.files.isEmpty)
        m.save(files: ["/a.pdf", "/b.pdf"])
        #expect(m.files == ["/a.pdf", "/b.pdf"])
        m.remember(pages: [(path: "/a.pdf", page: 4), (path: "/b.pdf", page: 0)])
        #expect(m.page(for: "/a.pdf") == 4)
        #expect(m.page(for: "/b.pdf") == 0)
        #expect(m.page(for: "/c.pdf") == nil)
        m.remember(pages: [(path: "/a.pdf", page: 7)])
        #expect(m.page(for: "/a.pdf") == 7)
    }

    @Test func memoryForgetsTheOldestPagesPastTheLimit() {
        let m = memory()
        m.remember(pages: (0...SessionMemory.pageLimit).map { (path: "/f\($0).pdf", page: 1) })
        #expect(m.page(for: "/f0.pdf") == 1)
        #expect(m.page(for: "/f\(SessionMemory.pageLimit).pdf") == nil)
    }

    @Test func reopeningAFileContinuesOnItsPage() async throws {
        let model = AppModel()
        model.memory = memory()
        let url = try copies(["resume.pdf"])[0]
        model.memory.remember(pages: [(path: url.path, page: 5)])
        model.open(url: url)
        await wait { model.tabs.contains { $0.url == url } }
        #expect(model.tabs.first { $0.url == url }?.currentPage == 5)
    }

    @Test func homeOffersLastSessionAndReopensIt() async throws {
        let model = AppModel()
        model.memory = memory()
        let urls = try copies(["one.pdf", "two.pdf"])
        model.lastSession = urls
        // Nothing open yet: the old list stays for next time.
        model.memory.save(files: urls.map(\.path))
        model.rememberSession()
        #expect(model.memory.files == urls.map(\.path))

        model.reopenLastSession()
        #expect(model.lastSession.isEmpty)
        await wait { model.tabs.count == 2 }
        // The files open side by side, so their tabs can come in either order.
        #expect(Set(model.tabs.compactMap(\.url)) == Set(urls))
        model.rememberSession()
        #expect(Set(model.memory.files) == Set(urls.map(\.path)))
    }

    // MARK: Suggestions

    @Test func suggestionsShowOnceAndCanBeDismissed() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture.path, password: nil)
        let tab = DocumentTab(summary: summary, url: fixture, engine: model.engine)
        let s = Suggestions.shared
        func shown(_ key: String) -> Bool {
            NoticeRegistry.providers.first { $0.key == key }?.make(model, tab) != nil
        }
        #expect(!shown("suggest-sanitize"))
        s.redacted.insert(tab.id)
        #expect(shown("suggest-sanitize"))
        s.dismiss("sanitize", tab)
        #expect(!shown("suggest-sanitize"))

        #expect(!shown("suggest-remove-password"))
        s.unlockedWithPassword.insert(tab.id)
        #expect(shown("suggest-remove-password"))

        // The showcase is about 3 MB: no Compress suggestion.
        #expect(!Suggestions.isLarge(tab))
        #expect(!shown("suggest-compress"))

        s.forget(tab.id)
        #expect(!shown("suggest-sanitize") && !shown("suggest-remove-password"))
    }

    // MARK: ⌘K words

    @Test func everydayWordsFindTheirTools() {
        #expect(SearchSynonyms.groups(for: "shrink").contains("compress"))
        #expect(SearchSynonyms.groups(for: "smaller").contains("compress"))
        #expect(SearchSynonyms.groups(for: "join").contains("combine"))
        #expect(SearchSynonyms.groups(for: "password").contains("protect"))
        #expect(SearchSynonyms.groups(for: "signature").contains("fill_sign"))
        #expect(SearchSynonyms.groups(for: "ocr").contains("scan"))
        #expect(SearchSynonyms.groups(for: "jo").isEmpty)
        // Every word points at a real tool.
        let ids = Set(AppModel().toolGroups.map(\.id))
        for groups in SearchSynonyms.words.values { #expect(Set(groups).isSubset(of: ids), "\(groups)") }
    }

    // MARK: Result toasts

    @Test func resultToastsCarryActions() throws {
        let model = AppModel()
        let pdf = try copies(["out.pdf"])[0]
        #expect(model.fileActions(pdf).map(\.title) == ["Show in Finder", "Open"])
        #expect(model.fileActions(pdf.deletingLastPathComponent()).map(\.title) == ["Show in Finder"])
        model.toast("Done", actions: model.fileActions(pdf))
        #expect(model.toasts.last?.actions.count == 2)
    }

    @Test func splitMessageNamesTheFolder() {
        let message = Organize.wroteMessage(WrittenFiles(count: 3, directory: "/Users/someone/Desktop"))
        #expect(message == "Saved 3 files in “Desktop”")
    }

    // MARK: Home card drops

    @Test func droppingOnAQuickActionCardOpensAndRunsTheTool() async throws {
        let model = AppModel()
        let url = try copies(["dropped.pdf"])[0]
        var done = false
        model.dropOnQuickAction([url]) { $0.run("optimize.reduce"); done = true }
        await wait { done }
        #expect(model.activeDialog == CPDialog.reduce)
        model.activeDialog = nil
    }
}
