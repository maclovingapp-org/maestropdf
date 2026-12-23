import SwiftUI

/// The Tags panel: find, browse and edit the document's structure tags (upstream `tags_ui::panel`).
struct TagsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            InspectorHeader(title: RightPanel.tags.title)
            if let tab = model.activeTab {
                TagsPanelBody(tab: tab)
            }
            Spacer(minLength: 0)
        }
    }
}

@MainActor
enum TagsData {
    /// The document's tags, read again only after an edit.
    static func tags(_ model: AppModel, _ tab: DocumentTab) -> [TagRecord] {
        let store = ReviewToolsStore.shared
        if let c = store.tagCache, c.document == tab.id, c.revision == tab.revision { return c.tags }
        let tags = (try? model.engine.tags(document: tab.id)) ?? []
        store.tagCache = (tab.id, tab.revision, tags)
        return tags
    }

    static func content(_ model: AppModel, _ tab: DocumentTab, _ tag: TagID) -> [TagContentRecord] {
        let store = ReviewToolsStore.shared
        if let c = store.tagContentCache, c.document == tab.id, c.revision == tab.revision, c.tag == tag { return c.items }
        let items = (try? model.engine.tagContent(document: tab.id, num: tag.num, generation: tag.generation)) ?? []
        store.tagContentCache = (tab.id, tab.revision, tag, items)
        return items
    }

    /// Select a checker finding's tag without discarding an unfinished edit.
    static func select(_ model: AppModel, _ tab: DocumentTab, _ tag: TagID) -> Bool {
        let store = ReviewToolsStore.shared
        let tags = tags(model, tab)
        guard let found = tags.first(where: { $0.tagID == tag }) else { return false }
        if store.tags.document == tab.id, let current = store.tags.selected.flatMap({ s in tags.first { $0.tagID == s } }), current.differs(from: store.tags.draft) {
            return false
        }
        store.tags.document = tab.id
        store.tags.selected = tag
        store.tags.draft = found.draft
        store.tags.query = ""
        store.tags.collapsed = []
        return true
    }

    /// The rows shown: collapsed branches hidden, or the matches of `query` with their ancestors.
    static func visible(_ tags: [TagRecord], query: String, collapsed: Set<TagID>) -> [TagRecord] {
        if query.isEmpty {
            var hiddenAfter: UInt32?
            return tags.filter { tag in
                if let level = hiddenAfter, tag.depth > level { return false }
                hiddenAfter = collapsed.contains(tag.tagID) ? tag.depth : nil
                return true
            }
        }
        let byID = Dictionary(tags.map { ($0.tagID, $0) }, uniquingKeysWith: { a, _ in a })
        var show = Set<TagID>()
        for tag in tags where tag.kind.lowercased().contains(query) || (tag.title?.lowercased().contains(query) ?? false) {
            var next: TagID? = tag.tagID
            for _ in 0...256 {
                guard let id = next, show.insert(id).inserted else { break }
                next = byID[id]?.parentID
            }
        }
        return tags.filter { show.contains($0.tagID) }
    }
}

private struct TagsPanelBody: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        let store = ReviewToolsStore.shared
        let tags = TagsData.tags(model, tab)
        if tags.isEmpty {
            EmptyStateView(symbol: Symbols.name(for: "tag"), message: String(localized: "This document has no editable structure tags."))
        } else {
            content(tags: tags, store: store)
                .onAppear { reset(tags) }
                .onChange(of: tab.id) { _, _ in reset(tags) }
        }
    }

    private func reset(_ tags: [TagRecord]) {
        let store = ReviewToolsStore.shared
        if store.tags.document != tab.id {
            store.tags.document = tab.id
            store.tags.selected = nil
            store.tags.query = ""
            store.tags.collapsed = []
        }
        if store.tags.selected.map({ s in !tags.contains { $0.tagID == s } }) ?? true, let first = tags.first {
            store.tags.selected = first.tagID
            store.tags.draft = first.draft
        }
    }

    @ViewBuilder
    private func content(tags: [TagRecord], store: ReviewToolsStore) -> some View {
        @Bindable var store = store
        let query = store.tags.query.lowercased()
        let matching = TagsData.visible(tags, query: query, collapsed: store.tags.collapsed)
        let parents = Set(tags.compactMap(\.parentID))
        let selectedTag = store.tags.selected.flatMap { s in tags.first { $0.tagID == s } }
        let dirty = selectedTag?.differs(from: store.tags.draft) ?? false
        let canEdit = (try? model.engine.tagsEditable(document: tab.id)) ?? false

        VStack(alignment: .leading, spacing: 6) {
            TextField("Find a tag", text: $store.tags.query, prompt: Text("Find a tag"))
                .textFieldStyle(.soft)
            Text("\(matching.count) tags").font(Typography.secondary).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matching, id: \.tagID) { tag in
                        TagRow(tag: tag, isParent: parents.contains(tag.tagID) && query.isEmpty, isCollapsed: store.tags.collapsed.contains(tag.tagID),
                               isSelected: store.tags.selected == tag.tagID, isEnabled: !dirty || store.tags.selected == tag.tagID) {
                            if store.tags.collapsed.contains(tag.tagID) { store.tags.collapsed.remove(tag.tagID) } else { store.tags.collapsed.insert(tag.tagID) }
                        } select: {
                            store.tags.selected = tag.tagID
                            store.tags.draft = tag.draft
                            if let p = tag.page { tab.go(to: Int(p)) }
                        }
                    }
                }
            }
            .frame(height: 150)
            .background(Palette.content.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            Divider()
            if let tag = selectedTag {
                ScrollView {
                    editor(tag: tag, tags: tags, dirty: dirty, canEdit: canEdit, store: store)
                        .padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, Metrics.panelPadding)
        .padding(.top, 4)
    }

    @ViewBuilder
    private func editor(tag: TagRecord, tags: [TagRecord], dirty: Bool, canEdit: Bool, store: ReviewToolsStore) -> some View {
        @Bindable var store = store
        let siblings = tag.parentID.map { parent in tags.filter { $0.parentID == parent } } ?? []
        let position = siblings.firstIndex { $0.tagID == tag.tagID }
        let before = position.flatMap { $0 > 0 ? siblings[$0 - 1] : nil }
        let after = position.flatMap { $0 + 1 < siblings.count ? siblings[$0 + 1] : nil }
        let draftChanged = tag.differs(from: store.tags.draft)

        VStack(alignment: .leading, spacing: 8) {
            Text("\(tag.num) \(tag.generation) R").font(Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
            if let p = tag.page {
                Button("Go to page \(p + 1)") { tab.go(to: Int(p)) }.controlSize(.small)
            }
            Group {
                field("Tag type", $store.tags.draft.kind, multiline: false)
                field("Title", $store.tags.draft.title, multiline: false)
                field("Actual text", $store.tags.draft.actualText, multiline: true)
                field("Alternate text", $store.tags.draft.alt, multiline: true)
                field("Language", $store.tags.draft.language, multiline: false)
            }
            .disabled(!canEdit)
            HStack(spacing: 6) {
                Button("Save tag properties") { save(tag) }
                    .disabled(!canEdit || store.tags.draft.kind.isEmpty || !draftChanged)
                Button("Revert changes") { store.tags.draft = tag.draft }
                    .disabled(!dirty)
            }
            HStack(spacing: 6) {
                Button("Move tag earlier") { move(tag, before, before: true) }.disabled(!canEdit || dirty || before == nil)
                Button("Move tag later") { move(tag, after, before: false) }.disabled(!canEdit || dirty || after == nil)
            }
            Button("Mark as artifact") {
                model.applyReviewEdit(tab) { try model.engine.markTagArtifact(document: tab.id, num: tag.num, generation: tag.generation) }
            }
            .disabled(!canEdit || dirty)
            .help("Remove this leaf tag from reading order and mark its direct content as an artifact")
            Divider()
            ForEach(Array(TagsData.content(model, tab, tag.tagID).enumerated()), id: \.offset) { _, item in
                Button { if let p = item.page { tab.go(to: Int(p)) } } label: {
                    Text(contentLabel(item)).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.textLink)
                .help(contentLabel(item))
            }
        }
        .controlSize(.small)
    }

    private func field(_ label: LocalizedStringKey, _ value: Binding<String>, multiline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typography.secondary).foregroundStyle(.secondary)
            if multiline {
                TextField(label, text: value, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.soft)
                    .labelsHidden()
            } else {
                TextField(label, text: value).textFieldStyle(.soft).labelsHidden()
            }
        }
    }

    private func contentLabel(_ item: TagContentRecord) -> String {
        let page = item.page.map { String(localized: "Go to page \($0 + 1)") }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (page, text.isEmpty) {
        case (let p?, false): return "MCID \(item.mcid) · \(p) · \(text)"
        case (let p?, true): return "MCID \(item.mcid) · \(p)"
        case (nil, false): return "MCID \(item.mcid) · \(text)"
        case (nil, true): return "MCID \(item.mcid)"
        }
    }

    private func save(_ tag: TagRecord) {
        let draft = ReviewToolsStore.shared.tags.draft
        model.applyReviewEdit(tab) { try model.engine.setTagProperties(document: tab.id, num: tag.num, generation: tag.generation, draft: draft) }
    }

    private func move(_ tag: TagRecord, _ anchor: TagRecord?, before: Bool) {
        guard let anchor else { return }
        model.applyReviewEdit(tab) {
            try model.engine.moveTag(document: tab.id, num: tag.num, generation: tag.generation, anchorNum: anchor.num, anchorGeneration: anchor.generation, before: before)
        }
    }
}

private struct TagRow: View {
    let tag: TagRecord
    let isParent: Bool
    let isCollapsed: Bool
    let isSelected: Bool
    let isEnabled: Bool
    let toggle: () -> Void
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        let title = (tag.title?.isEmpty == false ? tag.title : nil) ?? tag.kind
        HStack(spacing: 2) {
            if isParent {
                IconButton(isCollapsed ? "chevron.right" : "chevron.down", help: isCollapsed ? "Expand tag" : "Collapse tag", size: 18, symbolSize: 9, action: toggle)
            } else {
                Color.clear.frame(width: 18, height: 18)
            }
            Button(action: select) {
                Text("\(title) · \(tag.num)")
                    .font(Typography.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .trackingHover($isHovered)
            .help("\(title) · \(tag.num)")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        }
        .padding(.leading, CGFloat(min(tag.depth, 8)) * 12)
        .padding(.horizontal, 4)
    }
}
