import AppKit
import Testing
import UniformTypeIdentifiers
@testable import MaestroPDF

/// Several windows sharing one engine: moving tabs between windows, a tab's own window, dropping
/// a tab outside the strips, closing windows and finding files open elsewhere
/// (Docs/MULTI-WINDOW.md). Headless: the models are registered without real windows, and the
/// new-window opener is replaced so no window appears.
@MainActor
@Suite(.serialized)
struct MultiWindowTests {
    private let windows = AppWindows.shared

    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized
    }

    private func copy(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("multiwindow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: fixture, to: url)
        return url
    }

    @discardableResult
    private func openTab(_ model: AppModel, name: String) throws -> DocumentTab {
        let url = try copy(name)
        let summary = try model.engine.openFile(path: url.path, password: nil)
        let tab = DocumentTab(summary: summary, url: url, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        return tab
    }

    /// Two window models sharing one library, registered for the test's length.
    private func twoWindows() -> (AppLibrary, AppModel, AppModel) {
        let library = AppLibrary()
        let a = AppModel(library: library)
        let b = AppModel(library: library)
        windows.register(a)
        windows.register(b)
        return (library, a, b)
    }

    private func done(_ models: AppModel...) {
        models.forEach { windows.unregister($0) }
    }

    // MARK: Moving between windows

    @Test func aMovedTabKeepsItsDocumentEditsAndUndo() throws {
        let (_, a, b) = twoWindows()
        defer { done(a, b) }
        let first = try openTab(a, name: "first.pdf")
        let moving = try openTab(a, name: "moving.pdf")
        a.applyEdit(moving) { try a.engine.fillAddMark(document: moving.id, page: 0, x: 100, y: 100, mark: "check", author: "Test") }
        let marks = moving.summary.annotationCount
        #expect(marks > 0)
        #expect(moving.isDirty)
        Suggestions.shared.signed.insert(moving.id)
        defer { Suggestions.shared.forget(moving.id) }

        #expect(windows.move(moving.id, from: a, to: b))
        #expect(a.tabs.map(\.id) == [first.id])
        #expect(a.activeTabID == first.id)
        #expect(b.tabs.map(\.id) == [moving.id])
        #expect(b.activeTabID == moving.id)
        // The same tab object, still open in the engine with its changes; no close hook ran.
        #expect(b.tab(moving.id) === moving)
        #expect(moving.isDirty)
        #expect(Suggestions.shared.signed.contains(moving.id))
        b.run("app.undo")
        #expect(moving.summary.annotationCount < marks)

        // Back again: it rejoins at the end of the first window's tabs.
        #expect(windows.move(moving.id, from: b, to: a))
        #expect(a.tabs.map(\.id) == [first.id, moving.id])
        #expect(b.tabs.isEmpty)
        #expect(b.activeTabID == nil)
    }

    @Test func modelsWithDifferentEnginesNeverSwapTabs() throws {
        let a = AppModel()
        let b = AppModel()
        windows.register(a)
        windows.register(b)
        defer { done(a, b) }
        let tab = try openTab(a, name: "own.pdf")
        #expect(!windows.move(tab.id, from: a, to: b))
        #expect(a.tabs.map(\.id) == [tab.id])
        #expect(b.tabs.isEmpty)
    }

    @Test func droppingATabFromAnotherWindowMovesItThere() throws {
        let (_, a, b) = twoWindows()
        defer { done(a, b) }
        let a1 = try openTab(a, name: "a1.pdf")
        let a2 = try openTab(a, name: "a2.pdf")
        let b1 = try openTab(b, name: "b1.pdf")
        let b2 = try openTab(b, name: "b2.pdf")

        // On a tab of the other window: Move Tab Here puts it at that tab's place.
        #expect(b.anyTab(a2.id) === a2)
        b.moveTab(TabDropOffer(dragged: a2.id, target: b2.id))
        #expect(b.tabs.map(\.id) == [b1.id, a2.id, b2.id])
        #expect(a.tabs.map(\.id) == [a1.id])
        #expect(b.activeTabID == a2.id)

        // On the strip's free space: the end.
        a.receiveTab(b1.id, at: nil)
        #expect(a.tabs.map(\.id) == [a1.id, b1.id])
        #expect(b.tabs.map(\.id) == [a2.id, b2.id])

        // Within one window it only reorders.
        a.receiveTab(b1.id, at: 0)
        #expect(a.tabs.map(\.id) == [b1.id, a1.id])
    }

    @Test func mergeAllWindowsGathersEveryTab() throws {
        let (_, a, b) = twoWindows()
        defer { done(a, b) }
        let a1 = try openTab(a, name: "a1.pdf")
        let b1 = try openTab(b, name: "b1.pdf")
        let b2 = try openTab(b, name: "b2.pdf")
        windows.mergeAll(into: a)
        #expect(a.tabs.map(\.id) == [a1.id, b1.id, b2.id])
        #expect(b.tabs.isEmpty)
        #expect(windows.front === a)
    }

    // MARK: A tab's own window

    @Test func moveTabToNewWindowBuildsTheWindowFirst() throws {
        let (library, a, spare) = twoWindows()
        let saved = windows.opener
        var token: UUID?
        windows.opener = { token = $0 }
        defer { windows.opener = saved }

        let keep = try openTab(a, name: "keep.pdf")
        let moving = try openTab(a, name: "moving.pdf")
        a.switchMode(.edit)
        a.toggleRightPanel(.comments)

        a.moveTabToNewWindow(moving.id)
        let opened = try #require(token)
        let model = windows.claim(opened)
        defer { done(a, spare, model) }
        #expect(model !== a)
        #expect(model.library === library)
        #expect(model.tabs.map(\.id) == [moving.id])
        #expect(model.activeTabID == moving.id)
        #expect(model.mode == .edit)
        #expect(model.rightPanel == .comments)
        #expect(a.tabs.map(\.id) == [keep.id])

        // The only tab already has its window: nothing happens.
        token = nil
        a.moveTabToNewWindow(keep.id)
        #expect(token == nil)
        #expect(a.tabs.map(\.id) == [keep.id])
    }

    @Test func aTabLetGoOutsideEveryWindowGetsItsOwn() {
        let source = AppModel()
        let other = AppModel()
        let sourceFrame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let otherFrame = NSRect(x: 600, y: 0, width: 800, height: 600)
        // Front to back: `other` overlaps `source` and is in front.
        let list = [(model: other, frame: otherFrame), (model: source, frame: sourceFrame)]
        #expect(AppWindows.outcome(of: NSPoint(x: 100, y: 100), source: source, windows: list) == .stay)
        #expect(AppWindows.outcome(of: NSPoint(x: 700, y: 100), source: source, windows: list) == .join(ObjectIdentifier(other)))
        #expect(AppWindows.outcome(of: NSPoint(x: 1000, y: 100), source: source, windows: list) == .join(ObjectIdentifier(other)))
        #expect(AppWindows.outcome(of: NSPoint(x: 2000, y: 100), source: source, windows: list) == .newWindow)
        #expect(AppWindows.outcome(of: NSPoint(x: 100, y: 900), source: source, windows: []) == .newWindow)
    }

    @Test func aDroppedWindowKeepsItsSizeUnderThePointer() {
        let source = NSRect(x: 100, y: 100, width: 900, height: 700)
        let cascaded = AppWindows.frame(for: source, droppedAt: nil)
        #expect(cascaded.size == source.size)
        let dropped = AppWindows.frame(for: source, droppedAt: NSPoint(x: 600, y: 600))
        #expect(dropped.size == source.size)
    }

    // MARK: Closing, opening, remembering

    @Test func closingOneOfSeveralWindowsClosesItsDocuments() throws {
        let (library, a, b) = twoWindows()
        defer { done(a, b) }
        try openTab(a, name: "stays.pdf")
        let gone = try openTab(b, name: "gone.pdf")
        windows.windowWillClose(b)
        #expect(b.tabs.isEmpty)
        #expect(!windows.models.contains { $0 === b })
        #expect(library.closedTabs.last == gone.url)
        #expect(a.tabs.count == 1)
    }

    @Test func closingTheLastWindowKeepsItsDocuments() throws {
        let only = AppModel()
        windows.register(only)
        let tab = try openTab(only, name: "kept.pdf")
        windows.windowWillClose(only)
        #expect(only.tabs.map(\.id) == [tab.id])
        #expect(!windows.models.contains { $0 === only })
    }

    @Test func openingAFileOpenInAnotherWindowShowsItThere() throws {
        let (_, a, b) = twoWindows()
        defer { done(a, b) }
        let tab = try openTab(a, name: "shared.pdf")
        try openTab(a, name: "other.pdf")
        b.open(url: try #require(tab.url))
        #expect(b.tabs.isEmpty)
        #expect(a.activeTabID == tab.id)
        #expect(windows.front === a)
    }

    @Test func sessionMemoryCoversEveryWindow() throws {
        let (library, a, b) = twoWindows()
        defer { done(a, b) }
        library.lastSession = []
        let one = try openTab(a, name: "one.pdf")
        let two = try openTab(b, name: "two.pdf")
        a.rememberSession()
        let files = library.memory.files
        #expect(files.contains(try #require(one.url).path))
        #expect(files.contains(try #require(two.url).path))
    }

    @Test func eventsFindTheirWindowsModel() throws {
        let library = AppLibrary()
        let model = AppModel(library: library)
        // An offscreen window that is never shown.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        windows.register(model, window: window)
        defer { done(model) }
        #expect(windows.model(for: window) === model)
        #expect(model.window === window)
        #expect(windows.model(for: nil) == nil)
    }

    @Test func theTabDragTypeIsDeclared() {
        let declared = Bundle.main.infoDictionary?["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        #expect(declared.contains { $0["UTTypeIdentifier"] as? String == UTType.maestroTab.identifier })
    }
}
