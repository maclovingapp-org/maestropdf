import SwiftUI

/// This area's items in the page's right-click menu (upstream `canvas.rs` page menu): "Copy
/// Image" and "Copy Image in Original Format" when a picture is under the right-click (with any
/// tool, and over the comment layer too), then Copy, Add bookmark and Take a snapshot.
struct NavigationPageMenu: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    var body: some View {
        let tab = context.tab
        let page = context.page
        let state = ReadingStore.state(for: tab)
        let canCopy = (try? model.engine.canCopy(document: tab.id)) == true
        let canAssemble = (try? model.engine.readingPermissions(document: tab.id))?.assemble ?? false
        // The page content is read once, when the menu opens.
        let picture = pictureUnderPointer(state: state, page: page, tab: tab)
        if let picture {
            Button("Copy Image") { ReadingActions.copyImage(page: page, index: picture, originalFormat: false, model: model, tab: tab) }
                .disabled(!canCopy)
            Button("Copy Image in Original Format") { ReadingActions.copyImage(page: page, index: picture, originalFormat: true, model: model, tab: tab) }
                .disabled(!canCopy)
            Divider()
        }
        let hasText = ReadingActions.selectedText(model, tab: tab) != nil
        Button("Copy") {
            if hasText {
                model.run("edit.copy")
            } else if let picture {
                ReadingActions.copyImage(page: page, index: picture, originalFormat: false, model: model, tab: tab)
            }
        }
        .keyboardShortcut("c", modifiers: .command)
        .disabled(!canCopy || (!hasText && picture == nil))
        // Apple's on-device translation of the selected text.
        Button("Translate") {
            if let text = ReadingActions.selectedText(model, tab: tab) { TranslateRequest.shared.show(text) }
        }
        .disabled(!canCopy || !hasText)
        Divider()
        Button("Add bookmark") { BookmarkActions.add(model: model, tab: tab) }
            .disabled(!canAssemble)
        Button("Take a snapshot") { model.quickTool = .snapshot }
            .disabled(!canCopy)
    }

    /// The picture under the right-click, with any tool (upstream reads `context_at`, the point
    /// the menu opened at, whatever the tool).
    private func pictureUnderPointer(state: ReadingState, page: Int, tab: DocumentTab) -> UInt32? {
        guard let at = Self.clickPoint(context: context, state: state) else { return nil }
        return ReadingActions.image(at: at, page: page, model: model, tab: tab)
    }

    /// Where the menu opened on `context`'s page, in the page's own space (the unit the engine's
    /// hit tests take). The canvas's pointer tracks every tool and every overlay on the page; the
    /// reading layer's own record is the fallback for a menu opened before the pointer moved.
    static func clickPoint(context: PageContext, state: ReadingState, pointer: PagePointer = .shared) -> CGPoint? {
        if let view = pointer.point(in: context) {
            return PageMapper(tab: context.tab, page: context.page, scale: context.scale).toPage(view)
        }
        guard let last = state.pointer, last.page == context.page else { return nil }
        return last.at
    }
}
