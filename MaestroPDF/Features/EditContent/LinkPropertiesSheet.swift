import SwiftUI

/// Create Link / Link Properties (upstream `link_ui::body`): the appearance and the action.
struct LinkPropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft = EditContentState.shared.linkDraft ?? LinkDraft(key: EditPageKey(document: 0, page: 0), rect: EditRect(x0: 0, y0: 0, x1: 0, y1: 0))

    private enum LineStyle: Int, CaseIterable { case solid, dashed, underline }

    var body: some View {
        let pages = model.tab(draft.key.document)?.pageCount ?? 1
        DialogScaffold(symbol: "link", title: draft.index == nil ? String(localized: "Create link") : String(localized: "Link properties"),
                       subtitle: String(localized: "Choose how the link looks and where it goes when clicked."), width: 500) {
            Form {
                Section("Link Appearance") {
                    Picker("Link Type:", selection: $draft.appearance.visible) {
                        Text("Visible Rectangle").tag(true)
                        Text("Invisible Rectangle").tag(false)
                    }
                    Picker("Highlight Style:", selection: $draft.appearance.highlight) {
                        Text("None").tag(LinkHighlightStyle.none)
                        Text("Invert").tag(LinkHighlightStyle.invert)
                        Text("Outline").tag(LinkHighlightStyle.outline)
                        Text("Inset").tag(LinkHighlightStyle.inset)
                    }
                    if draft.appearance.visible {
                        Picker("Line Thickness:", selection: Binding(get: { draft.appearance.width <= 1 ? 1.0 : (draft.appearance.width <= 2 ? 2.0 : 3.0) }, set: { draft.appearance.width = $0 })) {
                            Text("Thin").tag(1.0)
                            Text("Medium").tag(2.0)
                            Text("Thick").tag(3.0)
                        }
                        Picker("Line Style:", selection: Binding(get: { draft.appearance.dashed ? LineStyle.dashed : (draft.appearance.underline ? .underline : .solid) }, set: { s in
                            draft.appearance.dashed = s == .dashed
                            draft.appearance.underline = s == .underline
                        })) {
                            Text("Solid").tag(LineStyle.solid)
                            Text("Dashed").tag(LineStyle.dashed)
                            Text("Underline").tag(LineStyle.underline)
                        }
                        LabeledContent("Color:") {
                            EditSwatchGrid(current: draft.appearance.color) { draft.appearance.color = $0 }
                        }
                    }
                }
                Section("Link Action") {
                    if draft.preserveAction {
                        Text("The existing action will be preserved.").foregroundStyle(.secondary)
                    } else {
                        Picker("Link Action", selection: $draft.web) {
                            Text("Open a web page").tag(true)
                            Text("Go to a page view").tag(false)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        TextField("Link URL", text: $draft.url, prompt: Text(verbatim: "https://example.org"))
                            .disabled(!draft.web)
                        HStack {
                            Text("Page")
                            TextField("Page", value: $draft.target, format: .number)
                                .frame(width: 60)
                                .labelsHidden()
                            Stepper("Page", value: $draft.target, in: 1...max(pages, 1)).labelsHidden()
                            Text("of \(pages)")
                        }
                        .disabled(draft.web)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .frame(minHeight: draft.appearance.visible ? 420 : 300)
        } footer: {
            if !ok {
                Text("Type the web address.").font(Typography.secondary).foregroundStyle(.secondary)
            }
            DialogButtons(primaryTitle: String(localized: "OK"), primaryEnabled: ok, cancel: { close() }, primary: { apply() })
        }
    }

    private var ok: Bool {
        let url = draft.url.trimmingCharacters(in: .whitespaces)
        return draft.preserveAction || !draft.web || (url.count > 3 && url != "https://")
    }

    private var target: EditLinkTarget {
        draft.web ? .web(url: draft.url.trimmingCharacters(in: .whitespaces)) : .page(page: UInt32(max(draft.target, 1) - 1))
    }

    private func apply() {
        guard let tab = model.tab(draft.key.document) else { return close() }
        let page = UInt32(draft.key.page)
        if let index = draft.index {
            model.applyEdit(tab) { try model.engine.setLink(document: tab.id, page: page, index: index, target: draft.preserveAction ? nil : target, appearance: draft.appearance) }
        } else {
            model.applyEdit(tab) { try model.engine.addLink(document: tab.id, page: page, rect: draft.rect, target: target, appearance: draft.appearance) }
        }
        close()
    }

    private func close() {
        EditContentState.shared.linkDraft = nil
        model.activeDialog = nil
        dismiss()
    }
}
