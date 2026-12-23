import AppKit
import SwiftUI
import Testing
@testable import MaestroPDF

/// Merge PDFs is easy to find: one tool, one page, several ways in (owner request, 2026-11-21).
@MainActor
struct MergeTests {
    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    @Test func theToolIsCalledMergePDFs() throws {
        let model = AppModel()
        let group = try #require(model.group("combine"))
        #expect(group.label == "Merge PDFs")
        #expect(group.sections.first?.items.first?.command == "page.combine")
        // Create a PDF still lists it, under a name that says what it does.
        let create = try #require(model.group("create"))
        #expect(create.sections.flatMap(\.items).contains { $0.label == "Merge multiple files" && $0.command == "create.multiple" })
    }

    @Test func fileMenuHasMergeWithAShortcut() throws {
        let model = AppModel()
        let merge = try #require(model.commands.first { $0.id == "page.combine" })
        #expect(merge.label == "Merge PDFs…")
        #expect(merge.shortcut?.key == "M")
        #expect(merge.shortcut?.shift == true)
        // No other command takes ⇧⌘M.
        #expect(model.commands.filter { $0.shortcut?.key == "M" && $0.shortcut?.shift == true && $0.shortcut?.command == true }.count == 1)
    }

    @Test func mergeAllOpenDocumentsFillsTheMergePage() throws {
        let model = AppModel()
        for _ in 0..<2 {
            let summary = try model.engine.openFile(path: fixture, password: nil)
            model.tabs.append(DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine))
        }
        model.activeTabID = model.tabs.first?.id
        model.home.combine.clear()
        model.mergeOpenDocuments()
        #expect(model.combineShowing)
        #expect(model.home.combine.rows.count == 2)
    }

    @Test func droppedPDFsGoToTheMergePage() throws {
        let model = AppModel()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try ["a", "b", "c"].map { name -> URL in
            let url = dir.appendingPathComponent("\(name).pdf")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: url)
            return url
        }
        model.home.combine.clear()
        model.mergeFiles(urls)
        #expect(model.combineShowing)
        #expect(model.home.combine.rows.count == 3)
        #expect(model.home.combine.rows.map(\.name) == ["a.pdf", "b.pdf", "c.pdf"])
    }

    /// Offscreen renders of Home (with the Merge PDFs card) and the Merge PDFs page, light and dark.
    /// Runs only when `HOME_SNAPSHOTS` names an output folder.
    nonisolated static var folder: URL? { ProcessInfo.processInfo.environment["HOME_SNAPSHOTS"].map { URL(fileURLWithPath: $0) } }

    @Test(.enabled(if: MergeTests.folder != nil)) func snapshots() throws {
        guard let folder = Self.folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = AppModel()

        func shot(_ name: String, width: CGFloat, height: CGFloat, scrolled: CGFloat = 0, settle: TimeInterval = 2, _ view: some View) {
            for dark in [false, true] {
                let host = NSHostingView(rootView: view.environment(model).frame(width: width, height: height).background(Palette.window))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                // Titled with a full-size content view, like the main window (never shown on screen).
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
                window.appearance = host.appearance
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(settle))
                host.layoutSubtreeIfNeeded()
                if scrolled > 0 {
                    // Scroll the tallest scroller, as if the user had scrolled the page.
                    func scrollers(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrollers) }
                    if let scroller = scrollers(host).max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) {
                        scroller.contentView.scroll(to: NSPoint(x: 0, y: scrolled))
                        scroller.reflectScrolledClipView(scroller.contentView)
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                }
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }

        shot("home", width: 1180, height: 820, HomeScreen())
        model.home.combine.clear()
        model.mergeFiles([URL(fileURLWithPath: fixture), URL(fileURLWithPath: fixture)])
        shot("merge-page", width: 1180, height: 820, CombinePage())

        // The top bar with Merge PDFs and a document open, in a narrow window: + Open keeps its
        // size and the tabs scroll (owner report, 2026-11-21: + rode up over the last tab).
        let summary = try model.engine.openFile(path: fixture, password: nil)
        model.tabs.append(DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine))
        for width: CGFloat in [906, 1180] { shot("top-bar-\(Int(width))", width: width, height: 64, TopBar().background(Palette.frame)) }

        // The whole window (owner decision, 2026-11-21): floating cards and a side panel that hugs
        // its rows, on Home, in Edit with a document, and in a short window where the panel scrolls.
        model.closeCombineTab()
        model.activate(nil)
        shot("window-home", width: 1280, height: 900, MainWindow())
        shot("window-home-short", width: 1280, height: 560, MainWindow())
        // Scrolled: the page must stop at the top bar, not show through it (owner report, 2026-11-21).
        shot("window-home-scrolled", width: 1280, height: 700, scrolled: 180, MainWindow())
        if let tab = model.tabs.last {
            model.activate(tab.id)
            model.switchMode(.edit)
            shot("window-edit", width: 1280, height: 820, MainWindow())
            // All tools with the comments panel and the toasts, then ⌘K over it.
            model.switchMode(.allTools)
            model.rightPanel = .comments
            model.toasts = [Toast(message: "Saved"), Toast(message: "The file could not be read.", title: "Export failed", kind: .error)]
            shot("window-comments", width: 1440, height: 900, MainWindow())
            model.toasts = []
            model.rightPanel = nil
            model.showingCommandSearch = true
            shot("window-search", width: 1280, height: 820, MainWindow())
            model.showingCommandSearch = false
            model.allToolsExpanded = true
            shot("window-all-tools", width: 1280, height: 820, MainWindow())
            model.allToolsExpanded = false
            // Text selected on a page with its actions, and the Find bar over the document.
            model.switchMode(.read)
            model.rightPanel = nil
            ReadingStore.state(for: tab).selection = ReadingActions.resolve(TextSelection(page: 0, span: .run(anchor: 0, head: 150)), in: model, tab: tab)
            ReadingActions.openFind(model, inPanel: false)
            shot("window-selection", width: 1280, height: 820, settle: 3, MainWindow())
        }
    }
}
