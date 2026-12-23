import AppKit
import SwiftUI

/// Edit a PDF, laid out as the upstream app's (Acrobat's) Edit panel: the title with Preferences and Close;
/// Format text while text is being edited or added; Modify page as a row of icon buttons and
/// Organize pages; Add content (all of it, owner request 2026-11-21); and Other options. A filter
/// appears once the panel lists many items.
struct EditPanel: View {
    @Environment(AppModel.self) private var model
    private let state = EditContentState.shared
    @State private var filter = ""

    /// The page operations shown as a row of icon buttons.
    private static let pageButtons = ["page.rotate", "page.insert", "page.delete", "page.extract"]
    /// Other options: the neighbouring tools.
    private static let otherTools = ["combine", "redact", "form"]

    var body: some View {
        let group = model.group("edit")
        let fromAllTools = model.mode != .edit
        VStack(spacing: 0) {
            PanelHeader(title: fromAllTools ? (group?.label ?? String(localized: "Edit a PDF")) : String(localized: "Edit")) {
                if fromAllTools { BackToAllToolsButton() }
            } trailing: {
                IconButton("gearshape", help: "Preferences", size: Metrics.headerButton, symbolSize: 12) { model.run("app.preferences") }
                IconButton("xmark", help: "Close panel", size: Metrics.headerButton, symbolSize: 12) { model.leftOpen = false }
            }
            .padding(.horizontal, Metrics.rowInset)
            Divider().padding(.horizontal, Metrics.rowInset)
            VStack(alignment: .leading, spacing: 0) {
                if model.quickTool == .editText, state.objectCount > 0 {
                    Text(state.objectCount == 1 ? String(localized: "1 object selected") : String(localized: "\(state.objectCount) objects selected"))
                        .font(Typography.body)
                    Text("Drag the selection to move it. Esc clears the selection.")
                        .font(Typography.secondary).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                }
                FormatSection()
            }
            .padding(.horizontal, Metrics.rowInset)
            .padding(.top, 6)
            if rowCount > PanelFilterField.threshold { PanelFilterField(text: $filter) }
            HuggingScrollView {
                if !filter.trimmingCharacters(in: .whitespaces).isEmpty {
                    filtered
                        .padding(.horizontal, Metrics.rowInset - 6)
                        .padding(.vertical, 8)
                } else {
                VStack(alignment: .leading, spacing: 2) {
                    SectionHeading(title: String(localized: "Modify page")).padding(.horizontal, 6)
                    HStack(spacing: 6) {
                        ForEach(Self.pageButtons, id: \.self) { command in
                            if let i = item(command) {
                                IconButton(Symbols.name(for: i.icon), help: LocalizedStringKey(i.label), size: 34, symbolSize: 15) { model.run(command) }
                                    .disabled(!model.isEnabled(command))
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 2)
                    if let i = item("page.organize") {
                        EditRow(item: i) {
                            if model.hasDocument { model.selectTool("organize") } else { model.run("page.organize") }
                        }
                    }

                    SectionHeading(title: String(localized: "Add content")).padding(.horizontal, 6)
                    ForEach(contentItems, id: \.command) { contentRow($0) }

                    SectionHeading(title: String(localized: "Other options")).padding(.horizontal, 6)
                    ForEach(Self.otherTools.compactMap(model.group), id: \.id) { otherRow($0) }
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.top, 2)
                .padding(.bottom, 16)
                }
            }
        }
    }

    /// Everything the panel lists, for the filter threshold.
    private var rowCount: Int { Self.pageButtons.count + 1 + contentItems.count + Self.otherTools.count }

    /// While filtering: one flat list of the matching commands and tools.
    @ViewBuilder private var filtered: some View {
        let page = (Self.pageButtons + ["page.organize"]).compactMap(item).filter { PanelFilterField.matches($0.label, filter) }
        let content = contentItems.filter { PanelFilterField.matches($0.label, filter) }
        let others = Self.otherTools.compactMap(model.group).filter { PanelFilterField.matches($0.label, filter) }
        VStack(alignment: .leading, spacing: 2) {
            ForEach(page, id: \.command) { i in
                EditRow(item: i) {
                    if i.command == "page.organize", model.hasDocument { model.selectTool("organize") } else { model.run(i.command) }
                }
                .disabled(i.command != "page.organize" && !model.isEnabled(i.command))
            }
            ForEach(content, id: \.command) { contentRow($0) }
            ForEach(others, id: \.id) { otherRow($0) }
            if page.isEmpty, content.isEmpty, others.isEmpty { NoFilterMatches() }
        }
    }

    @ViewBuilder private func contentRow(_ i: ToolItemInfo) -> some View {
        if i.actions.isEmpty {
            EditRow(item: i) { model.run(i.command) }
        } else {
            EditMenuRow(item: i)
        }
    }

    private func otherRow(_ other: ToolGroupInfo) -> some View {
        Button { model.selectTool(other.id) } label: {
            CompactRow(symbol: Symbols.name(for: other.icon), tint: .hue(red: other.hueRed, green: other.hueGreen, blue: other.hueBlue), title: other.label, isDimmed: !Self.ready(other.availability))
        }
        .buttonStyle(.plain)
        .help(Self.availabilityHelp(other.availability) ?? other.label)
    }

    private var items: [ToolItemInfo] { model.group("edit")?.sections.flatMap(\.items) ?? [] }

    private func item(_ command: String) -> ToolItemInfo? { items.first { $0.command == command } }

    private var contentItems: [ToolItemInfo] {
        (model.group("edit")?.sections.filter { $0.title == "Add content" }.flatMap(\.items) ?? []).filter { $0.command != "edit.edit_text" }
    }

    static func ready(_ a: ToolAvailability) -> Bool {
        if case .ready = a { return true }
        return false
    }

    static func availabilityHelp(_ a: ToolAvailability) -> String? {
        switch a {
        case .ready: nil
        case .planned(let m): String(localized: "Planned for milestone \(m)")
        case .provider: String(localized: "Optional: needs an AI provider you configure")
        }
    }
}

/// One row of the Edit panel: its icon and the label. A planned item is muted and says
/// when it ships when hovered.
private struct EditRow: View {
    let item: ToolItemInfo
    let action: () -> Void

    var body: some View {
        let ready = EditPanel.ready(item.availability)
        Button(action: action) {
            CompactRow(symbol: Symbols.name(for: item.icon), tint: ready ? .periwinkle : nil, title: item.label, isDimmed: !ready)
        }
        .buttonStyle(.plain)
        .help(EditPanel.availabilityHelp(item.availability) ?? item.label)
    }
}

/// A row with further commands (Add / Update / Remove), each enabled by its own needs.
private struct EditMenuRow: View {
    @Environment(AppModel.self) private var model
    let item: ToolItemInfo

    var body: some View {
        Menu {
            ForEach(Array(item.actions.enumerated()), id: \.element) { n, id in
                // Add stays usable with no document open: it asks for a file first.
                Button(model.command(id)?.label ?? id) { model.run(id) }
                    .disabled(!((n == 0 && !model.hasDocument) || model.isEnabled(id)))
            }
        } label: {
            CompactRow(symbol: Symbols.name(for: item.icon), tint: .periwinkle, title: item.label) {
                Image(icon: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}

/// Format text at the top of the Edit panel: for the paragraph being edited, the text being typed,
/// the selected added text or image, or the style new text gets.
private struct FormatSection: View {
    @Environment(AppModel.self) private var model
    private let state = EditContentState.shared

    var body: some View {
        if let p = state.paragraph, let tab = model.tab(p.key.document) {
            paragraphFormat(p, tab: tab)
        } else if let d = state.draft {
            VStack(alignment: .leading, spacing: 0) {
                if d.index == nil, model.quickTool == .addText { AddTextHint() }
                FormatTextControls(
                    look: d.style, fontShown: d.style.family.title,
                    paragraphs: FormatParagraphs(text: d.text, selection: d.selection, tidy: true),
                    onChange: { look, _ in state.restyleDraft(look, model: model) },
                    onFont: { if case .family(let f) = $0 { var l = d.style; l.family = f; state.restyleDraft(l, model: model) } },
                    onScript: { superscript in
                        guard var draft = state.draft,
                              let t = toggleTextScript(text: draft.text, start: UInt32(draft.selection.location), end: UInt32(draft.selection.location + draft.selection.length), superscript: superscript)
                        else { return }
                        draft.text = t.text
                        draft.selection = NSRange(location: Int(t.start), length: Int(t.end - t.start))
                        state.draft = draft
                    })
            }
        } else if let tab = model.activeTab, let item = state.selectedAddedItem(tab, engine: model.engine), let key = state.selectedAdded?.key {
            if let image = item.image {
                AddedImagePanel(image: image, page: key.page, index: item.index, tab: tab)
            } else if let style = item.style {
                FormatTextControls(look: style, fontShown: style.family.title, onChange: { look, _ in
                    model.applyEdit(tab) { try model.engine.updateAddedText(document: tab.id, page: UInt32(key.page), index: item.index, text: item.text ?? "", style: look) }
                    // The reusable style follows the selection.
                    state.newTextStyle = look
                }, onFont: { choice in
                    guard case .family(let f) = choice else { return }
                    var look = style
                    look.family = f
                    model.applyEdit(tab) { try model.engine.updateAddedText(document: tab.id, page: UInt32(key.page), index: item.index, text: item.text ?? "", style: look) }
                    state.newTextStyle = look
                })
            }
        } else if model.quickTool == .addText {
            AddTextHint()
            FormatTextControls(look: state.newTextStyle, fontShown: state.newTextStyle.family.title, onChange: { look, _ in state.newTextStyle = look }, onFont: { choice in
                if case .family(let f) = choice { state.newTextStyle.family = f }
            })
        }
    }

    private func paragraphFormat(_ p: ParagraphDraft, tab: DocumentTab) -> some View {
        let sources = state.sourceFonts(tab, engine: model.engine, page: p.key.page)
        return FormatTextControls(
            look: p.look,
            extras: TextExtras(underline: p.underline, lineSpacing: p.lineSpacing, charSpacing: p.charSpacing, scale: p.scale),
            sources: sources,
            fontShown: fontShown(p, sources: sources),
            mixedSize: p.selectionLook != nil && p.selectionLook?.size == nil && !p.sizeChosen,
            paragraphs: FormatParagraphs(text: p.text, selection: p.selection, tidy: false),
            onChange: { look, extras in
                state.formatParagraph({ d in
                    if look.size != d.look.size { d.sizeChosen = true }
                    d.look = look
                    if let e = extras {
                        d.underline = e.underline
                        d.lineSpacing = e.lineSpacing
                        d.charSpacing = e.charSpacing
                        d.scale = e.scale
                    }
                }, model: model)
            },
            onFont: { choice in
                switch choice {
                case .keepSource:
                    state.formatParagraph({ d in d.resource = nil; d.look.family = d.look0.family; d.familyChosen = false }, model: model)
                case .resource(let r):
                    state.formatParagraph({ d in d.resource = r }, model: model)
                case .family(let f):
                    state.formatParagraph({ d in d.resource = nil; d.look.family = f; d.familyChosen = true }, model: model)
                case .load:
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.font]
                    panel.message = String(localized: "Load font…")
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    model.applyEdit(tab) { try model.engine.registerTextFont(document: tab.id, page: UInt32(p.key.page), path: url.path) }
                case .installed(let path):
                    model.applyEdit(tab) { try model.engine.registerTextFont(document: tab.id, page: UInt32(p.key.page), path: path) }
                }
            },
            onScript: { superscript in
                guard var d = state.paragraph,
                      let t = toggleTextScript(text: d.text, start: UInt32(d.selection.location), end: UInt32(d.selection.location + d.selection.length), superscript: superscript)
                else { return }
                d.text = t.text
                d.selection = NSRange(location: Int(t.start), length: Int(t.end - t.start))
                state.paragraph = d
            })
    }

    /// The chosen page font, a standard family picked instead, or the paragraph's own font.
    private func fontShown(_ p: ParagraphDraft, sources: [EditSourceFont]) -> String {
        if let r = p.resource, let face = sources.first(where: { $0.resource == r })?.face { return face }
        if p.look.family != p.look0.family || p.familyChosen { return p.look.family.title }
        // What the selected runs share (upstream `selection_formatting`).
        if let sel = p.selectionLook {
            guard let font = sel.font else { return String(localized: "Mixed") }
            if !font.isEmpty { return font }
        }
        return p.block.font.isEmpty ? String(localized: "Keep source fonts") : p.block.font
    }
}

/// How to use Add text, above Format text.
private struct AddTextHint: View {
    var body: some View {
        Text("Click on the page to add text; each click starts a new box, and ✓ finishes. Drag items to move them, drag a corner to resize, double-click text to edit it.")
            .font(Typography.secondary)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 4)
    }
}

/// Edit image: rotate, flip, crop, replace (shown while an added image is selected).
private struct AddedImagePanel: View {
    @Environment(AppModel.self) private var model
    let image: AddedImageInfo
    let page: Int
    let index: UInt32
    let tab: DocumentTab

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeading(title: String(localized: "Edit image"))
            HStack(spacing: 4) {
                IconButton("rotate.left", help: "Rotate counterclockwise", size: 28, symbolSize: 13) { edit { try $0.turnAddedImage(document: tab.id, page: UInt32(page), index: index, quarterTurnsCcw: 1) } }
                IconButton("rotate.right", help: "Rotate clockwise", size: 28, symbolSize: 13) { edit { try $0.turnAddedImage(document: tab.id, page: UInt32(page), index: index, quarterTurnsCcw: 3) } }
                IconButton(Symbols.name(for: "flip-vertical-2"), help: "Flip horizontal", size: 28, symbolSize: 13) { edit { try $0.flipAddedImage(document: tab.id, page: UInt32(page), index: index, horizontal: true) } }
                IconButton(Symbols.name(for: "flip-horizontal-2"), help: "Flip vertical", size: 28, symbolSize: 13) { edit { try $0.flipAddedImage(document: tab.id, page: UInt32(page), index: index, horizontal: false) } }
                IconButton(Symbols.name(for: "replace"), help: "Replace image", size: 28, symbolSize: 13) { EditContent.replaceAddedImage(model, page: page, index: index) }
            }
            Text("Crop (% trimmed from each side)").font(Typography.secondary).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                ForEach(Array(["L", "B", "R", "T"].enumerated()), id: \.offset) { k, label in
                    Text(label).font(Typography.secondary).foregroundStyle(.secondary)
                    cropField(k)
                }
            }
            Divider().padding(.top, 4)
        }
        .controlSize(.small)
    }

    private func cropField(_ k: Int) -> some View {
        let most = 95.0
        let crop = image.crop.count == 4 ? image.crop : [0, 0, 0, 0]
        let room = max(0, most - crop[(k + 2) % 4] * 100)
        return TextField("", value: Binding(get: { (crop[k] * 1000).rounded() / 10 }, set: { v in
            var c = crop
            c[k] = min(max(v, 0), room) / 100
            guard c != crop else { return }
            edit { try $0.cropAddedImage(document: tab.id, page: UInt32(page), index: index, crop: c) }
        }), format: .number.precision(.fractionLength(0...1)))
        .textFieldStyle(.soft)
        .multilineTextAlignment(.trailing)
        .frame(width: 44)
        .accessibilityLabel(Text("Crop \(["left", "bottom", "right", "top"][k]) %"))
    }

    private func edit(_ change: (Engine) throws -> DocumentSummary) {
        model.applyEdit(tab) { try change(model.engine) }
    }
}
