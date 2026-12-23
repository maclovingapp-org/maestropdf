import AppKit
import SwiftUI

// Pages, Bookmarks, Layers, Attachments and Search panels; Find; the canvas's reading
// interactions (text selection and copy, links, marquee zoom, snapshot, column select, the page
// size hint); Word count.

extension CommandRouter {
    static func registerNavigationCommands(_ r: CommandRouter) {
        r.on("edit.find") { ReadingActions.openFind($0, inPanel: false) }
        r.on("edit.advanced_search") { ReadingActions.openFind($0, inPanel: true) }
        r.on("edit.copy") { m in
            if !ReadingActions.copy(m) { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
        }
        // "file.word_count" is handled by another area (merge decision).
        r.on("bookmark.add") { m in m.activeTab.map { BookmarkActions.add(model: m, tab: $0) } }
        r.on("bookmark.from_structure") { m in m.activeTab.map { BookmarkActions.fromStructure(model: m, tab: $0) } }
        r.on("bookmark.from_text_styles") { m in m.activeTab.map { BookmarkActions.fromTextStyles(model: m, tab: $0) } }
        // "edit.attach" is handled by another area (merge decision).

        r.rightPanel(.pages) { AnyView(ActiveTabPanel { PagesPanel(tab: $0) }) }
        r.rightPanel(.bookmarks) { AnyView(ActiveTabPanel { BookmarksPanel(tab: $0) }) }
        r.rightPanel(.layers) { AnyView(ActiveTabPanel { LayersPanel(tab: $0) }) }
        r.rightPanel(.attachments) { AnyView(ActiveTabPanel { AttachmentsPanel(tab: $0) }) }
        r.rightPanel(.search) { AnyView(ActiveTabPanel { SearchPanel(tab: $0) }) }

        r.dialog(NavWordCountSheet.key) { AnyView(NavWordCountSheet()) }
        r.dialog(TextStyleBookmarksSheet.key) { AnyView(TextStyleBookmarksSheet()) }
        r.dialog(LinkPrompt.key) { AnyView(LinkPromptSheet()) }
        r.dialog(RemoteLinkPrompt.key) { AnyView(RemoteLinkPromptSheet()) }

        // The page's right-click items this area owns (upstream canvas.rs page menu): Copy Image
        // over a picture, Copy, Add bookmark, Take a snapshot.
        r.pageMenu("navigation") { ctx in AnyView(NavigationPageMenu(context: ctx)) }
        r.onTabClose { id in
            ReadingStore.forget(id)
            ThumbnailCache.forget(id)
        }

        // The canvas with the find bar and page size hint over it.
        r.workspace("canvas") { AnyView(ActiveTabPanel { ReadingCanvas(tab: $0) }) }
        r.pageOverlay("navigation") { ctx in AnyView(ReadingLayer(context: ctx)) }
    }
}

/// A panel for the active document, keyed by it so per-document state never leaks across tabs.
struct ActiveTabPanel<Content: View>: View {
    @Environment(AppModel.self) private var model
    @ViewBuilder let content: (DocumentTab) -> Content

    var body: some View {
        if let tab = model.activeTab {
            content(tab)
                .id(tab.id)
                .onAppear {
                    ReadingKeys.install(model)
                    #if DEBUG
                    ReadingDebug.apply(model)
                    #endif
                }
        }
    }
}

/// Keys the reading view handles itself (upstream `navigation.rs`): ⌘C copies the selected text,
/// ⌘A selects the page's (or document's) text, Escape clears the selection, ⌘G / ⇧⌘G step
/// through matches. Text fields keep their own keys.
@MainActor
enum ReadingKeys {
    private static var monitor: Any?
    private static weak var model: AppModel?

    static func install(_ model: AppModel) {
        self.model = model
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { handle(e) }
            return handled ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard let model = AppWindows.shared.model(for: event.window) ?? model, let tab = model.activeTab,
              model.activeDialog == nil, !model.showingCommandSearch else { return false }
        guard let window = event.window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        if window.firstResponder is NSText { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let state = ReadingStore.state(for: tab)
        switch (key, flags) {
        case ("c", .command):
            return ReadingActions.copy(model)
        case ("a", .command):
            if state.pagesFocused, model.rightPanel == .pages { return state.selectAllPages(tab) }
            return ReadingActions.selectAll(model)
        case ("g", .command):
            guard state.find != nil else { return false }
            ReadingActions.step(model, forward: true)
            return true
        case ("g", [.command, .shift]):
            guard state.find != nil else { return false }
            ReadingActions.step(model, forward: false)
            return true
        default:
            if event.keyCode == 53, flags.isEmpty, state.selection != nil || state.allText {
                state.clearSelection()
                return true
            }
            return false
        }
    }
}
