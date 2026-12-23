import Foundation
import SwiftUI

// Comment and markup tools, the Comments panel, annotation editing.

extension CommandRouter {
    static func registerCommentsCommands(_ r: CommandRouter) {
        // The commenting tools (upstream `run_edit_command`, `CommentTool::from_command`).
        for tool in CommentTool.allCases {
            r.on(tool.command) { model in CommentCommands.useTool(tool, model) }
        }
        r.on("comment.list") { model in
            if model.rightPanel != .comments { model.toggleRightPanel(.comments) }
        }
        r.on("comment.flatten") { model in CommentActions(model)?.flatten() }
        r.on("comment.import") { model in CommentActions(model)?.importComments() }
        r.on("comment.export") { model in CommentActions(model)?.exportComments() }
        r.on("comment.summarize") { model in model.activeDialog = "comment.summarize" }
        r.on("comment.hide_all") { model in CommentActions(model)?.toggleHidden() }
        r.on("comment.copy") { model in
            guard let actions = CommentActions(model) else { return }
            if !actions.copySelected() { model.toast(String(localized: "Select comments to copy")) }
        }
        r.on("comment.paste") { model in CommentActions(model)?.paste() }
        // Edit › Copy/Cut/Paste act on selected comments while one is selected (upstream comment.copy).
        let commentSelected: CommandRouter.Condition = { m in
            guard let tab = m.activeTab, !TextEditing.isEditing else { return false }
            return CommentsStore.shared.state(tab).selected != nil
        }
        r.on("edit.copy", when: commentSelected) { $0.run("comment.copy") }
        r.on("edit.delete", when: commentSelected) { m in CommentActions(m)?.deleteSelected() }
        r.on("edit.cut", when: commentSelected) { m in
            guard let actions = CommentActions(m), actions.copySelected() else { return }
            actions.deleteSelected()
        }
        // The stamp palette is the Stamps tool's panel.
        // "comment.stamp" is handled by another area (merge decision).

        // A closed tab's commenting state and listing cache go with it.
        r.onTabClose { id in CommentsStore.shared.forget(id) }
        // Undo, redo or revert may have renumbered annotations anywhere: the selection and the
        // open editors close (upstream `history_step` → `CommentView::history_stepped`).
        r.onHistoryStep { tab in CommentsStore.shared.historyStepped(tab) }

        r.rightPanel(.comments) { AnyView(CommentsPanel()) }
        r.pageOverlay("comments") { ctx in AnyView(CommentLayer(context: ctx)) }
        r.dialog("comment.summarize") { AnyView(SummarizeCommentsSheet()) }
        HotbarRegistry.add("comments") { model in CommentHotbar.items(model) }
    }
}

@MainActor
enum CommentCommands {
    static func useTool(_ tool: CommentTool, _ model: AppModel) {
        let store = CommentsStore.shared
        store.useGroupTool(tool)
        model.quickTool = .comment(tool.command)
        if let actions = CommentActions(model) {
            actions.state.gesture = nil
            // A text selection made before picking a markup tool is marked right away.
            actions.markSelection(with: tool)
        }
        // Acrobat opens the Comments panel with the commenting tools, unless the user closed it.
        if model.rightPanel == nil, !store.panelClosed {
            model.toggleRightPanel(.comments)
        }
    }
}

/// Summarize Options (upstream `dialog_summarize_comments`).
struct SummarizeCommentsSheet: View {
    @Environment(AppModel.self) private var model
    @State private var sort = CommentsStore.shared.summarySort

    var body: some View {
        DialogScaffold(symbol: "text.bubble", title: String(localized: "Summarize options"),
                       subtitle: String(localized: "Creates a PDF that lists this document’s comments."), width: 460) {
            Form {
                Picker("Choose a layout:", selection: .constant(0)) {
                    Text("Comments only").tag(0)
                }
                .pickerStyle(.radioGroup)
                Picker("Sort comments by:", selection: $sort) {
                    ForEach(model.engine.commentSummarySorts(), id: \.self) { Text(LocalizedStringKey($0)).tag($0) }
                }
                .fixedSize()
            }
            .formStyle(.columns)
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Create PDF Comment Summary"),
                          cancel: { model.activeDialog = nil },
                          primary: {
                              CommentsStore.shared.summarySort = sort
                              model.activeDialog = nil
                              CommentActions(model)?.summarize(sort: sort)
                          })
        }
    }
}
