import AppKit
import SwiftUI

/// The Comments panel (upstream `ui/panels/comments_panel.rs` and its header in `right.rs`):
/// search, "Add a comment", cards grouped by page (or the sort's key) with their replies, status,
/// checkmark, menus and reply box; the header's filter and More options.
struct CommentsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let tab = model.activeTab {
            CommentsPanelContent(tab: tab)
        } else {
            VStack(spacing: 0) {
                InspectorHeader(title: String(localized: "Comments"))
                EmptyStateView(symbol: Symbols.name(for: "message-square-text"), message: String(localized: "No comments yet."))
                Spacer()
            }
        }
    }
}

private struct CommentsPanelContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: DocumentTab
    @State private var showFilter = false
    @FocusState private var searchFocused: Bool

    private var store: CommentsStore { .shared }
    private var state: CommentDocState { store.state(tab) }
    private var actions: CommentActions { CommentActions(model: model, tab: tab) }

    var body: some View {
        let listing = store.listing(tab, engine: model.engine)
        let items = listing?.items ?? []
        let count = listing?.count ?? 0
        let replies = listing?.replyCount ?? 0
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Comments"), count: "\(count)",
                            subtitle: replies > 0 ? (replies == 1 ? String(localized: "1 reply") : String(localized: "\(replies) replies")) : nil) {
                IconButton(Symbols.name(for: "search"), help: "Search comments", size: Metrics.headerButton, symbolSize: 13, isSelected: state.search != nil) {
                    if state.search == nil {
                        state.search = ""
                        searchFocused = true
                    } else {
                        state.search = nil
                    }
                }
                IconButton(Symbols.name(for: "filter"), help: "Filter comments", size: Metrics.headerButton, symbolSize: 13, isSelected: state.filterActive) {
                    showFilter.toggle()
                }
                .popover(isPresented: $showFilter, arrowEdge: .bottom) {
                    CommentFilterPopover(state: state, items: items)
                }
                moreMenu(listing)
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        fields(listing)
                        CommentCards(tab: tab, items: items, allowed: listing?.allowed ?? false)
                    }
                    .padding(.horizontal, Metrics.panelPadding - 4)
                    .padding(.bottom, 16)
                }
                .scrollIndicators(.automatic)
                .onChange(of: state.reveal) { _, reveal in
                    guard reveal, let key = state.selected else { return }
                    state.collapsedPages.remove(Int(key.page))
                    state.reveal = false
                    withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { reader.scrollTo(CardID(key), anchor: .center) }
                }
            }
        }
        .onAppear { store.panelClosed = false }
        .onDisappear { if model.rightPanel == nil { store.panelClosed = true } }
    }

    @ViewBuilder private func fields(_ listing: CommentListing?) -> some View {
        if state.search != nil {
            TextField("Search comments", text: Binding(get: { state.search ?? "" }, set: { state.search = $0 }))
                .textFieldStyle(.soft)
                .focused($searchFocused)
                .accessibilityLabel("Search comments")
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
        }
        if listing?.allowed ?? false {
            TextField("Add a comment", text: Binding(get: { state.addBox }, set: { state.addBox = $0 }))
                .textFieldStyle(.soft)
                .accessibilityLabel("Add a comment")
                .onSubmit {
                    let text = state.addBox
                    state.addBox = ""
                    actions.addFromPanel(text)
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
        }
    }

    private func moreMenu(_ listing: CommentListing?) -> some View {
        let hidden = listing?.hidden ?? false
        return Menu {
            Picker("Sort by", selection: Binding(get: { state.sort }, set: { state.sort = $0 })) {
                ForEach(CommentSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            if state.sort == .page {
                Divider()
                Button("Collapse all pages") { state.collapsedPages = Set((listing?.items ?? []).map { Int($0.page) }) }
                Button("Expand all pages") { state.collapsedPages = [] }
            }
            Divider()
            Button(hidden ? "Show all comments" : "Hide all comments") { model.run("comment.hide_all") }
            Button("Create PDF comment summary…") { model.run("comment.summarize") }
            Button("Export all to data file…") { model.run("comment.export") }
            Button("Import comments…") { model.run("comment.import") }
            Divider()
            Button("Flatten comments") { model.run("comment.flatten") }
        } label: {
            Image(icon: Symbols.name(for: "ellipsis")).font(.system(size: 13)).frame(width: 26, height: 26)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More options")
        .accessibilityLabel("More options")
    }
}

/// A card's scroll identity.
struct CardID: Hashable {
    let page: UInt32
    let index: UInt32
    init(_ k: CommentKey) { page = k.page; index = k.index }
}

/// The list of cards: filtered, sorted and grouped.
private struct CommentCards: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let items: [CommentItem]
    let allowed: Bool

    private var state: CommentDocState { CommentsStore.shared.state(tab) }

    var body: some View {
        let threads = CommentFiltering.threads(items)
        let roots = CommentFiltering.roots(items, threads: threads, state: state)
        if items.isEmpty {
            EmptyStateView(symbol: Symbols.name(for: "message-square-text"), message: String(localized: "No comments yet."),
                           detail: allowed ? String(localized: "Pick a tool in the quick bar, or type above.") : nil)
        } else if roots.isEmpty {
            Text("No comments match.").font(Typography.body).foregroundStyle(.secondary).padding(.horizontal, 4).padding(.top, 8)
        } else {
            let order = roots.filter { !(state.sort == .page && state.collapsedPages.contains(Int($0.page))) }.map { CommentKey(page: $0.page, index: $0.index) }
            let pageCounts = Dictionary(grouping: items.filter(\.isComment), by: { Int($0.page) }).mapValues(\.count)
            ForEach(Array(groups(roots).enumerated()), id: \.offset) { _, group in
                if state.sort == .page, let page = group.page {
                    PageGroupHeader(tab: tab, page: page, count: pageCounts[page] ?? 0)
                } else if let title = group.title {
                    Text(title).font(Typography.sectionHeading).foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.top, 10).padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                }
                if !(state.sort == .page && group.page.map { state.collapsedPages.contains($0) } ?? false) {
                    ForEach(group.items, id: \.index) { a in
                        let key = CommentKey(page: a.page, index: a.index)
                        CommentCard(tab: tab, item: a, thread: threads[key] ?? [], order: order, allowed: allowed)
                            .id(CardID(key))
                    }
                }
            }
        }
    }

    private struct Group {
        var page: Int?
        var title: String?
        var items: [CommentItem]
    }

    /// Group headers follow the sort key (none when sorted by date).
    private func groups(_ roots: [CommentItem]) -> [Group] {
        var out: [Group] = []
        for a in roots {
            let (page, title): (Int?, String?) = switch state.sort {
            case .page: (Int(a.page), nil)
            case .author: (nil, a.author ?? String(localized: "Unknown author"))
            case .type: (nil, a.kindLabel)
            case .color: (nil, a.color != nil ? "#\(a.colorKey)" : String(localized: "No colour"))
            case .date: (nil, nil)
            }
            if let last = out.last, last.page == page, last.title == title {
                out[out.count - 1].items.append(a)
            } else {
                out.append(Group(page: page, title: title, items: [a]))
            }
        }
        return out
    }
}

/// Threads, filters and sorting (upstream `comments_panel::show`).
enum CommentFiltering {
    /// Each comment's replies, status changes and checkmarks, in source order.
    static func threads(_ items: [CommentItem]) -> [CommentKey: [CommentItem]] {
        var out: [CommentKey: [CommentItem]] = [:]
        for a in items {
            guard let parent = a.parent else { continue }
            // A reply at any depth joins its comment's thread; a status stays with what it was set on.
            let key = a.state == nil ? (a.threadTop ?? parent) : parent
            out[key, default: []].append(a)
        }
        return out
    }

    static func matches(_ a: CommentItem, _ q: String) -> Bool {
        [a.author, a.contents, a.kindLabel].compactMap { $0 }.contains { $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    @MainActor
    static func roots(_ items: [CommentItem], threads: [CommentKey: [CommentItem]], state: CommentDocState) -> [CommentItem] {
        let q = state.search?.trimmingCharacters(in: .whitespaces) ?? ""
        var roots = items.filter(\.isComment).filter { a in
            let thread = threads[CommentKey(page: a.page, index: a.index)] ?? []
            if !q.isEmpty, !(matches(a, q) || thread.contains { matches($0, q) }) { return false }
            if state.hiddenTypes.contains(a.kindLabel) { return false }
            if state.hiddenAuthors.contains(a.author ?? "") { return false }
            if state.hiddenStatuses.contains(CommentThreads.status(thread) ?? "None") { return false }
            if state.hiddenColors.contains(a.colorKey) { return false }
            if state.hiddenChecks.contains(CommentThreads.isMarked(thread) ? "Checked" : "Unchecked") { return false }
            return true
        }
        switch state.sort {
        case .page: break
        case .author: roots = roots.enumerated().sorted { ($0.element.author ?? "").lowercased() == ($1.element.author ?? "").lowercased() ? $0.offset < $1.offset : ($0.element.author ?? "").lowercased() < ($1.element.author ?? "").lowercased() }.map(\.element)
        case .date: roots = roots.enumerated().sorted { ($0.element.modified ?? "") == ($1.element.modified ?? "") ? $0.offset < $1.offset : ($0.element.modified ?? "") > ($1.element.modified ?? "") }.map(\.element)
        case .type: roots = roots.enumerated().sorted { $0.element.kindLabel == $1.element.kindLabel ? $0.offset < $1.offset : $0.element.kindLabel < $1.element.kindLabel }.map(\.element)
        case .color: roots = roots.enumerated().sorted { $0.element.colorKey == $1.element.colorKey ? $0.offset < $1.offset : $0.element.colorKey < $1.element.colorKey }.map(\.element)
        }
        return roots
    }
}

/// "Page {label}" with its fold chevron and comment count.
private struct PageGroupHeader: View {
    let tab: DocumentTab
    let page: Int
    let count: Int
    private var state: CommentDocState { CommentsStore.shared.state(tab) }

    var body: some View {
        let open = !state.collapsedPages.contains(page)
        Button {
            if open { state.collapsedPages.insert(page) } else { state.collapsedPages.remove(page) }
        } label: {
            HStack(spacing: 4) {
                Image(icon: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .help(open ? "Collapse" : "Expand")
                Text("Page \(tab.pageLabel(page))").font(Typography.sectionHeading).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(count)").font(Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .accessibilityLabel(Text("Page \(tab.pageLabel(page)), \(count) comments"))
        .accessibilityHint(open ? Text("Collapse") : Text("Expand"))
    }
}

/// One comment thread (upstream `comments_panel::card`).
private struct CommentCard: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let item: CommentItem
    let thread: [CommentItem]
    let order: [CommentKey]
    let allowed: Bool
    @FocusState private var editorFocused: Bool

    private var key: CommentKey { CommentKey(page: item.page, index: item.index) }
    private var state: CommentDocState { CommentsStore.shared.state(tab) }
    private var actions: CommentActions { CommentActions(model: model, tab: tab) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous) }
    /// The card takes a hint of the pastel nearest the comment's own colour.
    private var pastel: Pastel { item.color.map { .nearest(red: $0.red, green: $0.green, blue: $0.blue) } ?? .cyan }

    var body: some View {
        let selected = state.isSelected(key)
        let primary = state.selected == key
        let marked = CommentThreads.isMarked(thread)
        let status = CommentThreads.status(thread)
        let replies = thread.filter { $0.state == nil }
        VStack(alignment: .leading, spacing: 4) {
            head(selected: selected, marked: marked).padding(.bottom, 3)
            VStack(alignment: .leading, spacing: 4) {
                if let e = state.editing, e.key == key {
                    InlineEditor(tab: tab, key: key, rows: 2)
                } else {
                    bodyText(selected: selected)
                }
                if let badge = StatusBadge.of(status) {
                    Label(badge.label, icon: badge.symbol)
                        .font(Typography.secondaryMedium)
                        .foregroundStyle(badge.color)
                        .labelStyle(.titleAndIcon)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.washInner, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            ForEach(replies, id: \.index) { r in
                ReplyRow(tab: tab, reply: r, pastel: pastel, selected: selected, allowed: allowed)
            }
            if primary, allowed { replyField }
        }
        .padding(8)
        .buttonStyle(.pill)
        .controlSize(.small)
        .pastelWash(pastel, in: shape)
        .overlay {
            if selected { shape.strokeBorder(Palette.accent, lineWidth: 2).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard allowed else { return }
            state.selectOnly(key)
            state.editing = (key, item.contents ?? "")
        }
        .onTapGesture { select() }
        // Assistive input (VoiceOver, Switch Control) activates it like a click.
        .accessibilityAction { select() }
        .help(String(localized: "\(item.kindLabel) — click to show it on the page"))
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("\(item.kindLabel) by \(item.author ?? String(localized: "Unknown author"))"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func select() {
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), !flags.contains(.command) {
            state.selectRange(order, key)
        } else if flags.contains(.command) {
            state.toggle(key)
        } else {
            state.selectOnly(key)
        }
        state.reply = ""
        tab.go(to: Int(item.page))
        state.flash = key
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if state.flash == key { state.flash = nil }
        }
    }

    private func head(selected: Bool, marked: Bool) -> some View {
        HStack(spacing: 8) {
            CommentAvatar(symbol: Symbols.name(for: item.icon), initials: nil, pastel: pastel)
            Text(item.author ?? String(localized: "Unknown author"))
                .font(Typography.bodyEmphasis)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if let m = item.modified {
                Spacer(minLength: 2)
                Text(m).font(Typography.secondary).foregroundStyle(Palette.commentDate).lineLimit(1).truncationMode(.tail)
            } else {
                Spacer(minLength: 2)
            }
            if item.locked {
                Image(icon: Symbols.name(for: "lock")).font(.system(size: 11)).foregroundStyle(.tertiary).help("Locked").accessibilityLabel("Locked")
            }
            if selected, allowed {
                IconButton(Symbols.name(for: "circle-check"), help: marked ? "Remove checkmark" : "Mark with checkmark", size: 22, symbolSize: 13, isSelected: marked) {
                    actions.mark(key, !marked)
                }
                cardMenu(marked: marked)
            } else if marked {
                Image(icon: Symbols.name(for: "circle-check")).font(.system(size: 12)).foregroundStyle(Palette.accent).help("Marked").accessibilityLabel("Marked")
            }
        }
    }

    @ViewBuilder private func bodyText(selected: Bool) -> some View {
        let text = item.contents ?? ""
        if text.isEmpty {
            Text(item.kindLabel).italic().font(Typography.body).foregroundStyle(.secondary).lineLimit(selected ? nil : 1)
        } else {
            Text(text).font(Typography.body).lineLimit(selected ? nil : 1).truncationMode(.tail)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: selected)
        }
    }

    private var replyField: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextField("Add a reply", text: Binding(get: { state.reply }, set: { state.reply = $0 }), axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.soft)
                .accessibilityLabel("Add a reply")
                .onSubmit(post)
            Button("Post", action: post)
                .buttonStyle(.pillPrimary)
                .disabled(state.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.top, 4)
    }

    private func post() {
        let text = state.reply
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        state.reply = ""
        actions.reply(key, text)
    }

    private func cardMenu(marked: Bool) -> some View {
        Menu {
            if let file = item.attachment {
                Button("Save attachment…") { actions.attachment(key, open: false) }
                if file.isPdf { Button("Open in a new tab") { actions.attachment(key, open: true) } }
                Divider()
            }
            Button("Edit") { state.editing = (key, item.contents ?? "") }
            Menu("Set status") {
                ForEach(CommentStatus.allCases, id: \.self) { s in Button(s.title) { actions.setStatus(key, s) } }
            }
            Button(marked ? "Remove checkmark" : "Mark with checkmark") { actions.mark(key, !marked) }
            Button("Copy text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.contents ?? "", forType: .string)
            }
            Button("Make Current Properties Default") { actions.makeDefault(key) }.disabled(item.defaultTool == nil)
            Button("Copy comment") {
                state.selectOnly(key)
                actions.copySelected()
            }
            Divider()
            Button("Delete") { actions.delete([key]) }.disabled(!item.deletable)
        } label: {
            Image(icon: Symbols.name(for: "ellipsis")).font(.system(size: 13)).frame(width: 22, height: 22)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("More")
    }
}

private extension VerticalAlignment {
    enum ReplyAuthorLine: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.top] }
    }

    /// A reply's author line, which its avatar centres on.
    static let replyAuthorLine = VerticalAlignment(ReplyAuthorLine.self)
}

/// A reply under a card, with its own "…" (Edit, Copy text, Delete).
private struct ReplyRow: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let reply: CommentItem
    let pastel: Pastel
    let selected: Bool
    let allowed: Bool

    private var key: CommentKey { CommentKey(page: reply.page, index: reply.index) }
    private var state: CommentDocState { CommentsStore.shared.state(tab) }

    var body: some View {
        // The avatar centres on the author line, as in a card's head.
        HStack(alignment: .replyAuthorLine, spacing: 8) {
            CommentAvatar(symbol: nil, initials: Self.initials(reply.author ?? "?"), pastel: pastel)
                .overlay(alignment: .top) {
                    // The thread line from the avatar above, outside the layout.
                    Rectangle().fill(Palette.separator).frame(width: 1.5, height: 6).offset(y: -6).accessibilityHidden(true)
                }
                .alignmentGuide(.replyAuthorLine) { $0[VerticalAlignment.center] }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(reply.author ?? String(localized: "Reply")).font(Typography.bodyEmphasis).lineLimit(1).truncationMode(.middle)
                    if let m = reply.modified { Text(m).font(Typography.secondary).foregroundStyle(Palette.commentDate).lineLimit(1) }
                    Spacer(minLength: 2)
                    if selected, allowed, !reply.grouped { menu }
                }
                .alignmentGuide(.replyAuthorLine) { $0[VerticalAlignment.center] }
                if let e = state.editing, e.key == key {
                    InlineEditor(tab: tab, key: key, rows: 1)
                } else {
                    Text(reply.contents ?? "").font(Typography.body).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
        .padding(.top, 2)
    }

    private var menu: some View {
        let actions = CommentActions(model: model, tab: tab)
        return Menu {
            Button("Edit") { state.editing = (key, reply.contents ?? "") }
            Button("Copy text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(reply.contents ?? "", forType: .string)
            }
            Divider()
            Button("Delete") { actions.delete([key]) }.disabled(!reply.deletable)
        } label: {
            Image(icon: Symbols.name(for: "ellipsis")).font(.system(size: 12)).frame(width: 20, height: 20)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options for this reply")
        .accessibilityLabel("Options for this reply")
    }

    static func initials(_ name: String) -> String {
        let s = name.split(separator: " ").compactMap(\.first).prefix(2).map(String.init).joined()
        return s.isEmpty ? "?" : s.uppercased()
    }
}

/// The inline editor in a card, with Save and Cancel.
private struct InlineEditor: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let key: CommentKey
    let rows: Int
    @FocusState private var focused: Bool
    private var state: CommentDocState { CommentsStore.shared.state(tab) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("", text: Binding(get: { state.editing?.text ?? "" }, set: { state.editing?.text = $0 }), axis: .vertical)
                .lineLimit(rows...8)
                .textFieldStyle(.soft)
                .focused($focused)
                .accessibilityLabel("Comment text")
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.command) || press.modifiers.contains(.control) else { return .ignored }
                    save()
                    return .handled
                }
                .onKeyPress(.escape) {
                    state.editing = nil
                    return .handled
                }
            HStack(spacing: 8) {
                Button("Save", action: save)
                    .buttonStyle(.pillPrimary)
                Button("Cancel") { state.editing = nil }
            }
        }
        .onAppear { focused = true }
    }

    private func save() {
        guard let e = state.editing else { return }
        state.editing = nil
        CommentActions(model: model, tab: tab).setContents(e.key, e.text)
    }
}

/// A 26 pt very light circle in the comment's pastel: its type glyph, or a replier's initials.
struct CommentAvatar: View {
    let symbol: String?
    let initials: String?
    let pastel: Pastel

    var body: some View {
        ZStack {
            Circle().fill(pastel.ground)
            if let symbol {
                Image(icon: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.black)
            }
            if let initials {
                Text(initials).font(Typography.secondaryEmphasis).foregroundStyle(.black)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }
}

/// The filter popup: Type, Author, Status, Colour and Checkmark, with Show all.
private struct CommentFilterPopover: View {
    let state: CommentDocState
    let items: [CommentItem]

    var body: some View {
        let comments = items.filter(\.isComment)
        let types = Array(Set(comments.map(\.kindLabel))).sorted()
        let authors = Array(Set(comments.map { $0.author ?? "" })).sorted()
        var seen = Set<String>()
        let colors = comments.sorted { $0.colorKey < $1.colorKey }.filter { seen.insert($0.colorKey).inserted }.map { ($0.colorKey, $0.color) }
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                section("Type")
                ForEach(types, id: \.self) { toggle(\.hiddenTypes, $0, label: $0) }
                Divider().padding(.vertical, 2)
                section("Author")
                ForEach(authors, id: \.self) { toggle(\.hiddenAuthors, $0, label: $0.isEmpty ? String(localized: "Unknown author") : $0) }
                Divider().padding(.vertical, 2)
                section("Status")
                ForEach(["None", "Accepted", "Rejected", "Cancelled", "Completed"], id: \.self) { s in
                    toggle(\.hiddenStatuses, s, label: CommentStatus.allCases.first { "\($0)".lowercased() == s.lowercased() }?.title ?? s)
                }
                Divider().padding(.vertical, 2)
                section("Colour")
                ForEach(colors, id: \.0) { key, c in
                    HStack(spacing: 6) {
                        toggle(\.hiddenColors, key, label: c.flatMap(CommentSwatches.name(of:)) ?? (key.isEmpty ? String(localized: "No colour") : "#\(key)"))
                        if let c {
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(c.swiftUI).frame(width: 12, height: 12).accessibilityHidden(true)
                        }
                    }
                }
                Divider().padding(.vertical, 2)
                section("Checkmark")
                toggle(\.hiddenChecks, "Checked", label: String(localized: "Checked"))
                toggle(\.hiddenChecks, "Unchecked", label: String(localized: "Unchecked"))
                if state.filterActive {
                    Button("Show all") { state.showAll() }.padding(.top, 6)
                }
            }
            .padding(14)
            .frame(minWidth: 200, alignment: .leading)
        }
        .frame(maxHeight: 480)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func section(_ title: LocalizedStringKey) -> some View {
        Text(title).font(Typography.sectionHeading).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }

    private func toggle(_ list: ReferenceWritableKeyPath<CommentDocState, Set<String>>, _ value: String, label: String) -> some View {
        Toggle(label, isOn: Binding(get: { !state[keyPath: list].contains(value) }, set: { shown in
            if shown { state[keyPath: list].remove(value) } else { state[keyPath: list].insert(value) }
        }))
        .toggleStyle(.checkbox)
        .lineLimit(1)
    }
}
