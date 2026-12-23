import AppKit
import Foundation
import Testing
@testable import MaestroPDF

/// Serialized: the tests share `CommentsStore.shared` and `Preferences.shared`.
@MainActor
@Suite(.serialized)
struct CommentsTests {
    /// Every tool's command id is a registry command, and the groups cover every tool once.
    @Test func toolsMatchTheRegistry() {
        let ids = Set(commands().map(\.id))
        for tool in CommentTool.allCases {
            #expect(ids.contains(tool.command), "\(tool.command) is not in the registry")
            #expect(CommentTool(command: tool.command) == tool)
            #expect(NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil) != nil, "\(tool.icon)")
        }
        let grouped = CommentTool.groups.flatMap { $0 }
        #expect(Set(grouped).count == grouped.count)
        #expect(Set(grouped) == Set(CommentTool.allCases))
        #expect(CommentTool.groups.map(\.first) == [.note, .highlight, .ink])
    }

    @Test func toolCapabilitiesFollowupstream() {
        #expect(CommentTool.allCases.filter(\.draws) == [.freehandHighlight, .ink, .line, .arrow, .rectangle, .oval, .eraser])
        #expect(CommentTool.allCases.filter(\.clicksPoints) == [.polygon, .polyLine, .cloud])
        #expect(CommentTool.allCases.filter(\.hasFill) == [.textBox, .rectangle, .oval, .polygon, .cloud, .callout])
        #expect(CommentTool.textBox.minWidth == 0 && CommentTool.ink.minWidth == 0.5)
    }

    /// View space ↔ the page view for every View ▸ Rotate View step.
    @Test func geometryRoundTrips() {
        let size = CGSize(width: 612, height: 792)
        for turns in 0..<4 {
            let p = ViewPoint(x: 100, y: 250)
            let o = CommentGeometry.toOverlay(p, size: size, quarterTurns: turns, scale: 1.5)
            let back = CommentGeometry.toView(o, size: size, quarterTurns: turns, scale: 1.5)
            #expect(abs(back.x - p.x) < 1e-9 && abs(back.y - p.y) < 1e-9, "turns \(turns)")
            // A screen step maps back to the view step that draws it.
            let (dx, dy) = CommentGeometry.unrotate(dx: 3, dy: 5, quarterTurns: turns)
            let moved = CommentGeometry.toOverlay(ViewPoint(x: p.x + dx, y: p.y + dy), size: size, quarterTurns: turns, scale: 1)
            let base = CommentGeometry.toOverlay(p, size: size, quarterTurns: turns, scale: 1)
            #expect(abs(moved.x - base.x - 3) < 1e-9 && abs(moved.y - base.y - 5) < 1e-9, "turns \(turns)")
        }
        let r = CommentGeometry.toOverlay(ViewRect(x: 10, y: 20, width: 30, height: 40), size: size, quarterTurns: 1, scale: 1)
        #expect(r.width == 40 && r.height == 30)
    }

    @Test func resizeKeepsProportionsFromACorner() {
        let r = CGRect(x: 0, y: 0, width: 100, height: 50)
        let free = CommentGeometry.resized(r, Handle(x: 1, y: 0), by: CGSize(width: 20, height: 99), ratio: nil)
        #expect(free == CGRect(x: 0, y: 0, width: 120, height: 50))
        let kept = CommentGeometry.resized(r, Handle(x: 1, y: 1), by: CGSize(width: 100, height: 0), ratio: 2)
        #expect(kept.width == 200 && kept.height == 100 && kept.origin == .zero)
        #expect(CommentGeometry.held(CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 3), shift: true) == CGPoint(x: 10, y: 0))
    }

    @Test func selectionTogglesAndRanges() {
        let s = CommentDocState()
        let a = CommentKey(page: 0, index: 1), b = CommentKey(page: 0, index: 2), c = CommentKey(page: 1, index: 0)
        s.selectOnly(a)
        s.toggle(b)
        #expect(s.selected == b && s.also == [a])
        s.toggle(b)
        #expect(s.selected == a && s.also.isEmpty)
        s.selectRange([a, b, c], c)
        #expect(s.selected == a && Set(s.also) == [b, c])
        #expect(s.selection.first == a)
        s.clearSelection()
        #expect(s.selection.isEmpty)
    }

    /// The panel's threads, filters and sort on the showcase.
    @Test func panelFiltersTheShowcase() throws {
        let engine = Engine()
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
        let doc = try engine.openFile(path: path, password: nil)
        _ = try engine.addTextComment(document: doc.id, page: 0, tool: .note, at: ViewPoint(x: 50, y: 50), to: nil, text: "Zebra note",
                                      style: commentToolDefaultStyle(tool: .note), author: "Zed")
        let listing = try engine.comments(document: doc.id)
        let threads = CommentFiltering.threads(listing.items)
        let state = CommentDocState()
        let all = CommentFiltering.roots(listing.items, threads: threads, state: state)
        #expect(all.count == Int(listing.count))
        state.search = "zebra"
        #expect(CommentFiltering.roots(listing.items, threads: threads, state: state).map(\.contents) == ["Zebra note"])
        state.search = nil
        state.hiddenAuthors = ["Zed"]
        #expect(CommentFiltering.roots(listing.items, threads: threads, state: state).count == all.count - 1)
        state.showAll()
        state.sort = .author
        let sorted = CommentFiltering.roots(listing.items, threads: threads, state: state).map { ($0.author ?? "").lowercased() }
        #expect(sorted == sorted.sorted())
    }

    @Test func swatchesAndStatus() {
        #expect(CommentSwatches.all.count == 10)
        #expect(CommentSwatches.name(of: CommentColor(red: 1, green: 0.94, blue: 0)) == "Yellow")
        #expect(CommentStatus.allCases == [.none, .accepted, .cancelled, .completed, .rejected])
        #expect(StatusBadge.of("Accepted") != nil && StatusBadge.of("None") == nil)
        #expect(CommentColor(red: 0, green: 0.47, blue: 0.84).hex == "#0077D6")
    }

    // MARK: Parity follow-ups

    private func showcase() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    private func openShowcase() throws -> (AppModel, DocumentTab) {
        let model = AppModel()
        let summary = try model.engine.openFile(path: showcase(), password: nil)
        let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        return (model, tab)
    }

    /// upstream `hover_tip`: author and text; nothing for replies, Fill & Sign marks, and (when
    /// Settings says so) highlights without text.
    @Test func hoverTipsFollowupstream() throws {
        let engine = Engine()
        let doc = try engine.openFile(path: showcase(), password: nil)
        _ = try engine.addTextComment(document: doc.id, page: 0, tool: .note, at: ViewPoint(x: 300, y: 300), to: nil, text: "Hello",
                                      style: commentToolDefaultStyle(tool: .note), author: "Ana")
        let listing = try engine.comments(document: doc.id)
        var note = try #require(listing.items.filter { $0.page == 0 && $0.subtype == "Text" && $0.author == "Ana" }.max { $0.index < $1.index })
        #expect(CommentHoverTip.text(note, hideEmptyHighlight: false) == "Ana\nHello")
        note.fillSign = true
        #expect(CommentHoverTip.text(note, hideEmptyHighlight: false) == nil)
        note.fillSign = false
        note.isReply = true
        #expect(CommentHoverTip.text(note, hideEmptyHighlight: false) == nil)
        var bare = note
        bare.isReply = false
        bare.subtype = "Highlight"
        bare.contents = nil
        #expect(CommentHoverTip.text(bare, hideEmptyHighlight: false) == "Ana")
        #expect(CommentHoverTip.text(bare, hideEmptyHighlight: true) == nil)
        bare.contents = "Check this"
        #expect(CommentHoverTip.text(bare, hideEmptyHighlight: true) == "Ana\nCheck this")
        bare.author = nil
        #expect(CommentHoverTip.text(bare, hideEmptyHighlight: true) == "Highlight\nCheck this")

        // The topmost under the pointer that has something to say.
        let page0 = listing.items.filter { $0.page == 0 && $0.isComment && $0.subtype != "Popup" }
        let real = try #require(page0.first { $0.author == "Ana" && $0.contents == "Hello" })
        let inside = ViewPoint(x: real.frame.x + real.frame.width / 2, y: real.frame.y + real.frame.height / 2)
        #expect(CommentHoverTip.topItem(page0, at: inside)?.index == real.index)
        #expect(CommentHoverTip.top(page0, at: inside, hideEmptyHighlight: false) == "Ana\nHello")
        #expect(CommentHoverTip.top(page0, at: ViewPoint(x: -50, y: -50), hideEmptyHighlight: false) == nil)

        // Not with the freehand tools, during a gesture or while composing.
        #expect(CommentHoverTip.shown(tool: nil, gesture: nil, composing: false))
        #expect(CommentHoverTip.shown(tool: .rectangle, gesture: nil, composing: false))
        #expect(!CommentHoverTip.shown(tool: .ink, gesture: nil, composing: false))
        #expect(!CommentHoverTip.shown(tool: .eraser, gesture: nil, composing: false))
        #expect(!CommentHoverTip.shown(tool: nil, gesture: .place(xfdf: "", count: 1), composing: false))
        #expect(!CommentHoverTip.shown(tool: nil, gesture: nil, composing: true))
    }

    /// upstream: a text selection made before picking a markup tool is marked right away.
    @Test func pickingAMarkupToolMarksTheSelection() throws {
        let (model, tab) = try openShowcase()
        tab.layout = .single
        #expect(ReadingActions.selectAll(model))
        let sel = try #require(ReadingStore.state(for: tab).selection)
        #expect(!sel.quads.isEmpty)
        let before = try model.engine.comments(document: tab.id).items.filter { $0.subtype == "Underline" }.count
        model.run("comment.underline")
        #expect(model.quickTool == .comment("comment.underline"))
        let after = try model.engine.comments(document: tab.id).items.filter { $0.subtype == "Underline" }
        #expect(after.count == before + 1)
        #expect(ReadingStore.state(for: tab).selection == nil)
        let mark = try #require(after.filter { Int($0.page) == sel.page }.max { $0.index < $1.index })
        #expect(mark.author == CommentsStore.shared.author, "\(String(describing: mark.author)) vs \(CommentsStore.shared.author)")
        #expect(CommentsStore.shared.state(tab).selected == CommentKey(page: mark.page, index: mark.index),
                "\(String(describing: CommentsStore.shared.state(tab).selected)) vs \(mark.page)/\(mark.index)")

        // Without a selection, or with a tool that doesn't mark text, nothing is added.
        let count = try model.engine.comments(document: tab.id).count
        model.run("comment.highlight")
        #expect(ReadingActions.selectAll(model))
        model.run("comment.ink")
        #expect(try model.engine.comments(document: tab.id).count == count)
        #expect(ReadingStore.state(for: tab).selection != nil)
    }

    /// `r.onTabClose` drops the closed document's commenting state.
    @Test func closingATabForgetsItsCommentState() throws {
        let (model, tab) = try openShowcase()
        let store = CommentsStore.shared
        store.state(tab).selectOnly(CommentKey(page: 0, index: 0))
        _ = store.listing(tab, engine: model.engine)
        #expect(store.remembers(tab.id))
        model.close(tab.id)
        #expect(!store.remembers(tab.id))
    }

    /// Released drawings stay painted until a fresh raster of their page, at most 20 s.
    @Test func releasedDrawingsSettle() {
        let now = Date()
        let d = SettlingDrawing(page: 2, tool: .ink, points: [ViewPoint(x: 1, y: 1)], style: commentToolDefaultStyle(tool: .ink), revision: 5, since: now)
        #expect(d.paints(page: 2, revision: 5, fresh: false, now: now))
        #expect(d.paints(page: 2, revision: 6, fresh: false, now: now))
        #expect(!d.paints(page: 2, revision: 5, fresh: true, now: now))
        #expect(!d.paints(page: 1, revision: 5, fresh: false, now: now))
        #expect(!d.paints(page: 2, revision: 4, fresh: false, now: now))
        #expect(!d.paints(page: 2, revision: 5, fresh: false, now: now.addingTimeInterval(21)))
        #expect(SettlingDrawing.settles(.rectangle) && !SettlingDrawing.settles(.polygon) && !SettlingDrawing.settles(.eraser))

        let s = CommentDocState()
        s.settle(SettlingDrawing(page: 0, tool: .polygon, points: [], style: commentToolDefaultStyle(tool: .polygon), revision: 1, since: now))
        #expect(s.settling.isEmpty)
        for i in 0..<20 { s.settle(SettlingDrawing(page: i % 2, tool: .line, points: [], style: commentToolDefaultStyle(tool: .line), revision: i, since: now)) }
        #expect(s.settling.count == SettlingDrawing.limit)
        s.pageRendered(0)
        #expect(s.settling.allSatisfy { $0.page == 1 })
    }

    /// The real drawing path keeps a stroke settling at the revision that holds it.
    @Test func drawingAStrokeSettlesIt() throws {
        let (model, tab) = try openShowcase()
        let actions = CommentActions(model: model, tab: tab)
        actions.addDrawn(page: 0, tool: .ink, points: [ViewPoint(x: 100, y: 100), ViewPoint(x: 150, y: 140)])
        let s = actions.state
        #expect(s.settling.count == 1)
        #expect(s.settling.first?.revision == tab.revision)
        #expect(s.settling.first?.paints(page: 0, revision: tab.revision, fresh: false) == true)
    }

    /// A right-click selects the comment under the pointer first, and lets copied comments go.
    @Test func rightClickSelectsFirst() throws {
        let (model, tab) = try openShowcase()
        model.quickTool = .select
        let actions = CommentActions(model: model, tab: tab)
        let s = actions.state
        s.clearSelection()
        let items = try #require(actions.listing).items.filter { $0.isComment && $0.subtype != "Popup" && !$0.parts.isEmpty }
        let a = try #require(items.first)
        let page = items.filter { $0.page == a.page }
        let centres = page.map { c in ViewPoint(x: c.parts[0].x + c.parts[0].width / 2, y: c.parts[0].y + c.parts[0].height / 2) }
        let at = try #require(centres.first)
        let top = try #require(CommentHoverTip.topItem(page, at: at))
        s.hover = (Int(a.page), at)
        #expect(!CommentKeys.rightClick(model: model, actions: actions))
        #expect(s.selected == CommentKey(page: top.page, index: top.index))

        // Already among the selected: the selection stays.
        let other = CommentKey(page: 99, index: 99)
        s.also = [other]
        #expect(!CommentKeys.rightClick(model: model, actions: actions))
        #expect(s.also == [other])

        // Placing copied comments: the right-click lets them go and opens no menu.
        s.gesture = .place(xfdf: "<xfdf/>", count: 1)
        #expect(CommentKeys.rightClick(model: model, actions: actions))
        #expect(s.gesture == nil)

        // Off the pages nothing happens.
        s.hover = nil
        s.clearSelection()
        #expect(!CommentKeys.rightClick(model: model, actions: actions))
        #expect(s.selected == nil)
    }

    /// The name on new comments is Settings ▸ Comment's, or the login name while that is blank.
    @Test func authorFollowsSettings() {
        let prefs = Preferences.shared
        let saved = prefs.author
        defer { prefs.author = saved }
        prefs.author = "Reviewer Q"
        #expect(CommentsStore.shared.author == "Reviewer Q")
        prefs.author = "   "
        #expect(CommentsStore.shared.author == commentDefaultAuthor())
        CommentsStore.shared.author = String(repeating: "x", count: 300)
        #expect(prefs.author.count == Preferences.maxAuthorChars)
    }

    /// upstream `history_step`: Undo, Redo and Revert close the selection and the inline editor
    /// (`r.onHistoryStep`), since (page, index) keys may now name other annotations.
    @Test func historyStepsResetCommentState() throws {
        let (model, tab) = try openShowcase()
        let store = CommentsStore.shared
        defer { store.forget(tab.id) }
        let s = store.state(tab)
        store.apply(model, tab) {
            try model.engine.addTextComment(document: tab.id, page: 0, tool: .note, at: ViewPoint(x: 200, y: 200), to: nil, text: "Undo me",
                                            style: commentToolDefaultStyle(tool: .note), author: "T")
        }
        let key = CommentKey(page: 0, index: 0)
        // Undo and Redo as the shell's handlers run them (the edit, then `r.onHistoryStep`); the
        // Home area's own app.undo/app.redo handlers don't call the hooks yet. Revert through
        // the command itself.
        let steps: [(String, () -> Void)] = [
            ("undo", { model.applyEdit(tab) { try model.engine.undo(document: tab.id) }; model.router.historyHandlers.forEach { $0(tab) } }),
            ("redo", { model.applyEdit(tab) { try model.engine.redo(document: tab.id) }; model.router.historyHandlers.forEach { $0(tab) } }),
            ("revert", { model.run("file.revert") }),
        ]
        for (name, step) in steps {
            s.selectOnly(key)
            s.also = [CommentKey(page: 0, index: 1)]
            s.editing = (key, "unsaved")
            step()
            #expect(s.selected == nil && s.also.isEmpty, "\(name) keeps the selection")
            #expect(s.editing == nil, "\(name) keeps the editor")
        }
        // Another document's state is left alone.
        let other = try model.engine.openFile(path: showcase(), password: nil)
        let otherTab = DocumentTab(summary: other, url: nil, engine: model.engine)
        defer { store.forget(otherTab.id) }
        #expect(otherTab.id != tab.id)
        store.state(otherTab).selectOnly(key)
        store.historyStepped(tab)
        #expect(store.state(otherTab).selected == key)
    }

    /// The quick bar's Colour, Fill and Border buttons show their colours (upstream
    /// `quick_bar_colour`, `fill_button`, `border_colour_button`); with a text box this tool made
    /// selected, the border button shows that comment's own border.
    @Test func hotbarColourControlsShowSwatches() throws {
        let (model, tab) = try openShowcase()
        let store = CommentsStore.shared
        defer { store.forget(tab.id) }
        model.quickTool = .comment(CommentTool.textBox.command)
        let items = CommentHotbar.items(model)
        let style = store.style(.textBox)
        let colour = try #require(items.first { $0.id == "comment.colour" })
        #expect(colour.swatch == style.color.swiftUI)
        let fill = try #require(items.first { $0.id == "comment.fill" })
        #expect(fill.swatch == style.fill?.swiftUI, "no fill shows the crossed-out symbol")
        let border = try #require(items.first { $0.id == "comment.border" })
        #expect(border.swatch == (style.borderColor ?? style.color).swiftUI)

        // A selected text box with its own border colour.
        store.apply(model, tab) {
            try model.engine.addTextComment(document: tab.id, page: 0, tool: .textBox, at: ViewPoint(x: 100, y: 100), to: nil, text: "Box",
                                            style: style, author: "T")
        }
        let listing = try #require(store.listing(tab, engine: model.engine))
        let box = try #require(listing.items.filter { $0.page == 0 && $0.defaultTool == .textBox && !$0.locked }.max { $0.index < $1.index })
        let key = CommentKey(page: box.page, index: box.index)
        let red = CommentColor(red: 0.89, green: 0.13, blue: 0.13)
        store.apply(model, tab) { try model.engine.setCommentBorderColor(document: tab.id, key: key, color: red) }
        store.state(tab).selectOnly(key)
        let shown = CommentHotbar.borderShown(.textBox, model)
        #expect(shown.key == key)
        #expect(shown.shown.map { CommentSwatches.same($0, red) } == true)
        let selectedBorder = try #require(CommentHotbar.items(model).first { $0.id == "comment.border" })
        #expect(selectedBorder.swatch == shown.shown?.swiftUI)

        // Another tool doesn't restyle it.
        #expect(CommentHotbar.borderShown(.callout, model).key == nil)
    }
}
