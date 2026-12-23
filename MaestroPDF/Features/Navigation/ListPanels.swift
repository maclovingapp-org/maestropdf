import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Inspector ▸ Layers (upstream `right.rs` 234-264): a row per layer that shows or hides it.
struct LayersPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        let state = ReadingStore.state(for: tab)
        let _ = state.listsRevision
        let _ = tab.revision
        let layers = (try? model.engine.layers(document: tab.id)) ?? []
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Layers"), count: "\(layers.count)") {
                if !layers.isEmpty {
                    Menu {
                        Button("Reset to Initial Visibility") {
                            model.applyEdit(tab) { try model.engine.resetLayers(document: tab.id) }
                        }
                    } label: {
                        Image(icon: "ellipsis").font(.system(size: 12)).frame(width: 26, height: 26)
                    }
                    .menuStyle(.button)
                    .buttonStyle(IconButtonStyle())
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Layer options")
                    .accessibilityLabel("Layer options")
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    if layers.isEmpty {
                        EmptyStateView(symbol: Symbols.name(for: "layers"), message: String(localized: "This document has no layers."))
                    }
                    ForEach(Array(layers.enumerated()), id: \.offset) { index, layer in
                        LayerRowView(layer: layer) {
                            model.applyEdit(tab) { try model.engine.setLayerVisible(document: tab.id, layer: UInt32(index), visible: !layer.visible) }
                        }
                    }
                }
                .padding(.horizontal, Metrics.panelPadding - 6)
                .padding(.bottom, 12)
            }
        }
    }
}

private struct LayerRowView: View {
    let layer: LayerRow
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                Image(icon: Symbols.name(for: layer.visible ? "eye" : "eye-off"))
                    .font(.system(size: Metrics.rowSymbolSize))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(layer.name)
                    .font(Typography.body)
                    .foregroundStyle(layer.visible ? .primary : .tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 32)
            .background {
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).fill(isHovered ? Palette.hover.opacity(0.7) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .help(layer.visible ? "Hide layer" : "Show layer")
        .accessibilityLabel(Text(layer.name))
        .accessibilityValue(Text(layer.visible ? "Shown" : "Hidden"))
    }
}

/// Inspector ▸ Attachments (upstream `right.rs` 282-378).
struct AttachmentsPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        let state = ReadingStore.state(for: tab)
        let _ = state.listsRevision
        let _ = tab.summary
        let attachments = (try? model.engine.attachments(document: tab.id)) ?? []
        let attachable = (try? model.engine.readingPermissions(document: tab.id))?.modify ?? false
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Attachments"), count: "\(attachments.count)")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if attachable {
                        Button("Attach a file…") { AttachmentActions.attach(model: model, tab: tab) }
                            .buttonStyle(.pill)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                    }
                    if attachments.isEmpty {
                        EmptyStateView(symbol: Symbols.name(for: "paperclip"), message: String(localized: "This document has no attachments."))
                    }
                    ForEach(Array(attachments.enumerated()), id: \.offset) { index, attachment in
                        AttachmentRowView(tab: tab, index: index, attachment: attachment)
                    }
                }
                .padding(.horizontal, Metrics.panelPadding - 6)
                .padding(.bottom, 12)
            }
        }
    }
}

private struct AttachmentRowView: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let index: Int
    let attachment: AttachmentRow
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(icon: Symbols.name(for: "paperclip"))
                .font(.system(size: Metrics.rowSymbolSize))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name)
                    .font(Typography.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(attachment.name)
                Text(meta)
                    .font(Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            HStack(spacing: 0) {
                if let key = attachment.deleteKey {
                    IconButton(Symbols.name(for: "trash-2"), help: "Delete attachment", size: 28, symbolSize: 13) { delete(key) }
                }
                if attachment.isPdf {
                    IconButton(Symbols.name(for: "file-input"), help: "Open in a new tab", size: 28, symbolSize: 13) { open() }
                }
                IconButton(Symbols.name(for: "file-down"), help: "Save attachment…", size: 28, symbolSize: 13) { save() }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).fill(isHovered ? Palette.hover.opacity(0.7) : .clear)
        }
        .contentShape(Rectangle())
        .trackingHover($isHovered)
        // A double-click opens a PDF in a new tab; any other file is saved.
        .onTapGesture(count: 2) { attachment.isPdf ? open() : save() }
        .contextMenu {
            if attachment.isPdf { Button("Open in a new tab") { open() } }
            Button("Save attachment…") { save() }
            if let key = attachment.deleteKey { Button("Delete attachment") { delete(key) } }
        }
    }

    private var meta: String {
        var parts: [String] = []
        if let size = attachment.size { parts.append(ByteSize.text(size)) }
        if let label = attachment.pageLabel { parts.append(String(localized: "on page \(label)")) }
        if let d = attachment.description, !d.isEmpty { parts.append(d) }
        return parts.joined(separator: "  ·  ")
    }

    private func bytes() -> Data? {
        do {
            return Data(try model.engine.attachmentBytes(document: tab.id, index: UInt32(index)))
        } catch {
            model.toast(error.localizedDescription)
            return nil
        }
    }

    private func open() {
        guard let data = bytes() else { return }
        model.openNew(name: attachment.fileName, bytes: data)
    }

    private func save() {
        guard let data = bytes() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.fileName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            model.toast(String(localized: "Saved \(url.path)"))
        } catch {
            model.toast(String(localized: "Couldn't save: \(error.localizedDescription)"))
        }
    }

    private func delete(_ key: String) {
        model.applyEdit(tab) { try model.engine.deleteAttachment(document: tab.id, key: key) }
        ReadingStore.state(for: tab).listsRevision += 1
    }
}

@MainActor
enum AttachmentActions {
    /// Edit ▸ Attach a file…: a document-level attachment, then the Attachments panel.
    static func attach(model: AppModel, tab: DocumentTab) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "Attach a file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.applyEdit(tab) { try model.engine.attachFile(document: tab.id, path: url.path) }
        ReadingStore.state(for: tab).listsRevision += 1
        if model.rightPanel != .attachments { model.toggleRightPanel(.attachments) }
    }
}

/// Inspector ▸ Search (Edit ▸ Advanced search, ⇧⌘F; upstream `search_ui.rs`): the find
/// search with every match listed by page.
struct SearchPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        let state = ReadingStore.state(for: tab)
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Search"))
            if let find = state.find {
                SearchPanelBody(tab: tab, find: find)
            } else {
                Color.clear.onAppear { ReadingActions.openFind(model, inPanel: true) }
            }
        }
    }
}

private struct SearchPanelBody: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    @Bindable var find: FindState
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What word or phrase would you like to search for?")
                .font(Typography.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Search", text: $find.query)
                .textFieldStyle(.soft)
                .focused($focused)
                .accessibilityLabel("Search")
            HStack(spacing: 14) {
                Toggle("Whole words only", isOn: $find.wholeWords)
                Toggle("Case-sensitive", isOn: $find.caseSensitive)
            }
            .toggleStyle(.checkbox)
            .font(Typography.body)
            Text(status).font(Typography.bodyEmphasis).padding(.top, 4)
        }
        .padding(.horizontal, Metrics.panelPadding)
        .padding(.bottom, 6)
        .onAppear {
            find.inPanel = true
            focused = true
        }
        .onChange(of: find.focusRequest) { _, _ in focused = true }
        .onChange(of: find.key, initial: true) { _, _ in ReadingActions.rerun(find, model: model, tab: tab) }
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(find.matches.prefix(2000).enumerated()), id: \.offset) { i, hit in
                        if i == 0 || find.matches[i - 1].page != hit.page {
                            Text("Page \(Int(hit.page) + 1)")
                                .font(Typography.secondary).foregroundStyle(.secondary)
                                .padding(.top, 6)
                        }
                        SearchResultRow(hit: hit, selected: find.current == i) {
                            ReadingActions.go(to: i, find: find, tab: tab)
                        }
                        .id(i)
                    }
                }
                .padding(.horizontal, Metrics.panelPadding - 4)
                .padding(.bottom, 12)
            }
            .onChange(of: find.current) { _, c in if let c { reader.scrollTo(c) } }
        }
    }

    private var status: String {
        guard !find.query.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        let (s, p) = (find.searchedPages, tab.pageCount)
        if find.matches.isEmpty, s < p { return String(localized: "Searching… \(s) of \(p) pages") }
        let n = find.matches.count
        let count = n == 1 ? String(localized: "1 instance") : String(localized: "\(n) instances")
        return s < p ? count + String(localized: " (searching… \(s) of \(p) pages)") : count
    }
}

private struct SearchResultRow: View {
    let hit: FindHit
    let selected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            (Text("…\(hit.before) ").foregroundStyle(.secondary)
                + Text(hit.hit).fontWeight(.semibold).foregroundStyle(.primary)
                + Text(" \(hit.after)…").foregroundStyle(.secondary))
                .font(Typography.body)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                        .fill(selected ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .help("Go to this result")
    }
}

/// File ▸ Word count… (upstream `word_count_ui`).
struct NavWordCountSheet: View {
    static let key = "navigation.word_count"
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var currentPageOnly = false
    @State private var excludeTables = false
    @State private var excludeCode = false
    @State private var excludeImages = false
    @State private var result: Result<NavWordCountReport, Error>?

    var body: some View {
        DialogScaffold(symbol: "textformat.123", title: String(localized: "Word count"),
                       subtitle: String(localized: "Counts the words and characters in this document."), width: 420) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Current page only", isOn: $currentPageOnly)
                Divider()
                Toggle("Exclude tagged tables", isOn: $excludeTables)
                Toggle("Exclude tagged code blocks", isOn: $excludeCode)
                Toggle("Exclude image/OCR text", isOn: $excludeImages)
                Text("Exclusions use PDF tags. Untagged tables and code remain included. Image exclusion also removes invisible text.")
                    .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                switch result {
                case let .success(report):
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        row("Words", report.total.words)
                        row("Characters", report.total.characters)
                        row("Characters without spaces", report.total.charactersWithoutSpaces)
                        row("Pages counted", report.pagesCounted)
                    }
                    if report.pagesWithoutText > 0 {
                        Text("Some pages contain no countable text. Scanned images need OCR first.").font(Typography.secondary).foregroundStyle(.secondary)
                    }
                    if report.unclassifiedStructure {
                        Text("Some content could not be classified safely and was kept in the count.").font(Typography.secondary).foregroundStyle(.secondary)
                    }
                case let .failure(error):
                    Text(error.localizedDescription).font(Typography.body).foregroundStyle(Palette.danger)
                case nil:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Counting words…").font(Typography.body).foregroundStyle(.secondary)
                    }
                }
            }
            .font(Typography.body)
            .toggleStyle(.checkbox)
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"),
                          cancel: { model.activeDialog = nil; dismiss() },
                          primary: { model.activeDialog = nil; dismiss() })
        }
        .task(id: "\(currentPageOnly)\(excludeTables)\(excludeCode)\(excludeImages)\(model.activeTab?.revision ?? 0)") { await count() }
    }

    private func row(_ label: LocalizedStringKey, _ value: UInt64) -> some View {
        GridRow {
            Text(label)
            Text("\(value)").fontWeight(.semibold).monospacedDigit()
        }
    }

    private func count() async {
        guard let tab = model.activeTab else { return }
        result = nil
        let (engine, id) = (model.engine, tab.id)
        let page = currentPageOnly ? UInt32(tab.currentPage) : nil
        let (t, c, i) = (excludeTables, excludeCode, excludeImages)
        let r = await Task.detached { () -> Result<NavWordCountReport, Error> in
            do { return .success(try engine.navigationWordCount(document: id, page: page, excludeTables: t, excludeCode: c, excludeImages: i)) } catch { return .failure(error) }
        }.value
        guard !Task.isCancelled else { return }
        result = r
    }
}
