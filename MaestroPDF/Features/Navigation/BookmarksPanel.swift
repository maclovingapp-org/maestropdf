import AppKit
import SwiftUI

/// Inspector ▸ Bookmarks (upstream `panels/bookmarks.rs` and `right.rs`): search, the nested
/// outline with inline rename, and the bookmark menus.
struct BookmarksPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    static let swatches: [(LocalizedStringKey, [Double])] = [
        ("Yellow", [1.0, 0.94, 0.0]), ("Orange", [1.0, 0.54, 0.0]), ("Red", [0.89, 0.13, 0.13]), ("Pink", [1.0, 0.37, 0.64]),
        ("Purple", [0.54, 0.25, 0.82]), ("Blue", [0.0, 0.47, 0.84]), ("Light blue", [0.36, 0.75, 0.98]), ("Green", [0.18, 0.62, 0.36]),
        ("Gray", [0.5, 0.5, 0.5]), ("Black", [0.0, 0.0, 0.0]),
    ]

    var body: some View {
        let state = ReadingStore.state(for: tab)
        let _ = state.listsRevision
        let outline = (try? model.engine.outline(document: tab.id)) ?? OutlineSnapshot(rows: [], more: false)
        let editable = (try? model.engine.readingPermissions(document: tab.id))?.assemble ?? false
        VStack(spacing: 0) {
            InspectorHeader(title: String(localized: "Bookmarks")) {
                if editable {
                    IconButton(Symbols.name(for: "bookmark-plus"), help: "New bookmark (⌘B)", size: Metrics.headerButton, symbolSize: 13) {
                        BookmarkActions.add(model: model, tab: tab)
                    }
                }
                if editable || !outline.rows.isEmpty {
                    optionsMenu(outline: outline, editable: editable, state: state)
                }
            }
            if !outline.rows.isEmpty {
                searchRow(state)
                    .padding(.horizontal, Metrics.panelPadding)
                    .padding(.bottom, 6)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if outline.rows.isEmpty {
                        EmptyStateView(symbol: Symbols.name(for: "bookmark"), message: String(localized: "This document has no bookmarks."))
                    }
                    let rows = visibleRows(outline.rows, state: state)
                    if searching(state), rows.isEmpty, !outline.rows.isEmpty {
                        Text("No matches.").font(Typography.body).foregroundStyle(.secondary).padding(.vertical, 6)
                    }
                    ForEach(rows, id: \.path) { row in
                        BookmarkRowView(tab: tab, row: row, editable: editable, searching: searching(state))
                    }
                    if outline.more {
                        Text("Some bookmarks are not shown here: the panel lists a limited number, nested a limited depth.")
                            .font(Typography.secondary).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, Metrics.panelPadding - 6)
                .padding(.bottom, 12)
            }
        }
    }

    private func searching(_ state: ReadingState) -> Bool {
        !state.bookmarkQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func searchRow(_ state: ReadingState) -> some View {
        @Bindable var state = state
        return HStack(spacing: 6) {
            Text("Search").font(Typography.body)
            TextField("Search", text: $state.bookmarkQuery, prompt: Text(""))
                .textFieldStyle(.soft)
                .labelsHidden()
                .accessibilityLabel("Search")
            IconButton("xmark", help: "Clear", size: Metrics.headerButton, symbolSize: 11) { state.bookmarkQuery = "" }
                .disabled(state.bookmarkQuery.isEmpty)
        }
    }

    private func optionsMenu(outline: OutlineSnapshot, editable: Bool, state: ReadingState) -> some View {
        Menu {
            if editable {
                Button("New bookmarks from structure") { BookmarkActions.fromStructure(model: model, tab: tab) }
                Button("New bookmarks from text styles…") { BookmarkActions.fromTextStyles(model: model, tab: tab) }
                Button("Paste bookmarks") { BookmarkActions.paste(model: model, tab: tab, parent: [], index: UInt32.max) }
                    .disabled(!model.engine.bookmarkCanPaste())
            }
            if !outline.rows.isEmpty {
                Button("Expand all bookmarks") { expand(outline.rows, levels: .max, state: state) }
                Button("Expand top-level bookmarks") { expand(outline.rows, levels: 1, state: state) }
                Button("Collapse all bookmarks") { expand(outline.rows, levels: 0, state: state) }
            }
        } label: {
            Image(icon: "ellipsis").font(.system(size: 12)).frame(width: 26, height: 26)
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Bookmark options")
        .accessibilityLabel("Bookmark options")
    }

    private func expand(_ rows: [BookmarkRow], levels: Int, state: ReadingState) {
        for row in rows where row.childCount > 0 {
            state.bookmarkOpen[row.path] = row.path.count - 1 < levels
        }
    }

    /// The rows to draw: children of collapsed bookmarks are hidden; while searching, the
    /// matches and their ancestors, all expanded.
    private func visibleRows(_ rows: [BookmarkRow], state: ReadingState) -> [BookmarkRow] {
        if searching(state) {
            let query = Self.fold(state.bookmarkQuery.trimmingCharacters(in: .whitespaces))
            var keep = Set<[UInt32]>()
            for row in rows where Self.fold(row.title).contains(query) {
                var p = row.path
                while !p.isEmpty {
                    keep.insert(p)
                    p.removeLast()
                }
            }
            if let renaming = state.renaming {
                var p = renaming
                while !p.isEmpty { keep.insert(p); p.removeLast() }
            }
            return rows.filter { keep.contains($0.path) }
        }
        var out: [BookmarkRow] = []
        var hiddenBelow: [UInt32]?
        for row in rows {
            if let h = hiddenBelow, row.path.starts(with: h), row.path.count > h.count { continue }
            hiddenBelow = nil
            out.append(row)
            let open = state.bookmarkOpen[row.path] ?? row.open
            if row.childCount > 0, !open { hiddenBelow = row.path }
        }
        return out
    }

    /// Case folding as the engine's search folds (Turkish dotted and dotless i, final sigma).
    static func fold(_ s: String) -> String {
        var out = ""
        for c in s {
            switch c {
            case "I", "i", "\u{130}", "\u{131}": out.append("i")
            case "Σ", "σ", "ς": out.append("σ")
            default: out.append(contentsOf: String(c).lowercased())
            }
        }
        return out
    }
}

struct BookmarkRowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let tab: DocumentTab
    let row: BookmarkRow
    let editable: Bool
    let searching: Bool
    @State private var isHovered = false
    @FocusState private var renameFocused: Bool

    var body: some View {
        let state = ReadingStore.state(for: tab)
        let depth = row.path.count - 1
        let open = searching || (state.bookmarkOpen[row.path] ?? row.open)
        HStack(alignment: .top, spacing: 4) {
            Group {
                if row.childCount > 0 {
                    Button {
                        state.bookmarkOpen[row.path] = !open
                    } label: {
                        Image(icon: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(searching)
                    .help(open ? "Collapse" : "Expand")
                    .accessibilityLabel(open ? "Collapse" : "Expand")
                } else {
                    Color.clear.frame(width: 16, height: 16)
                }
            }
            if state.renaming == row.path {
                renameField(state)
                pageLabel.hidden()
            } else {
                Text(row.title)
                    .font(.app(12.5, row.bold ? .semibold : (depth == 0 ? .medium : .regular)))
                    .italic(row.italic)
                    .foregroundStyle(titleColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                pageLabel
            }
        }
        .padding(.leading, CGFloat(depth) * 16 + 4)
        .padding(.trailing, 6)
        // The rename field is taller than a label: trim the padding so the row keeps its height (L06).
        .padding(.vertical, state.renaming == row.path ? 2 : 6)
        .frame(minHeight: Metrics.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).fill(isHovered ? Palette.hover.opacity(0.7) : .clear)
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .trackingHover($isHovered)
        .onTapGesture(count: 2) {
            if editable { BookmarkActions.startRename(row, state: state) }
        }
        // Simultaneous so a single click navigates at once (no wait for a double-click). It also
        // fires with the disclosure button's click, so a click on the chevron, or in the rename
        // field, does not navigate.
        .simultaneousGesture(SpatialTapGesture().onEnded { tap in
            let chevronEnd = CGFloat(depth) * 16 + 4 + 16 + 2
            guard state.renaming != row.path, let page = row.page else { return }
            if row.childCount > 0, tap.location.x < chevronEnd { return }
            ReadingActions.show(page: Int(page), y: row.top.map { CGFloat($0) }, tab: tab)
        })
        .contextMenu { if editable { menu(state) } }
        .help(row.title)
        .accessibilityElement(children: .combine)
        .accessibilityAction {
            guard let page = row.page else { return }
            ReadingActions.show(page: Int(page), y: row.top.map { CGFloat($0) }, tab: tab)
        }
        .accessibilityAction(named: "Rename") { if editable { BookmarkActions.startRename(row, state: state) } }
        .accessibilityAddTraits(.isButton)
    }

    private var titleColor: Color {
        guard let c = row.color, c.count == 3 else { return .primary }
        let (r, g, b) = (Double(c[0]), Double(c[1]), Double(c[2]))
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // Kept readable on the panel: a dark title in dark mode, or a pale one in light mode,
        // falls back to the label colour.
        if colorScheme == .dark, luminance < 0.25 { return .primary }
        if colorScheme == .light, luminance > 0.85 { return .primary }
        return Color(.sRGB, red: r, green: g, blue: b)
    }

    @ViewBuilder private var pageLabel: some View {
        if let page = row.page, tab.summary.pages.indices.contains(Int(page)) {
            Text(tab.pageLabel(Int(page)))
                .font(Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 72, alignment: .trailing)
                .padding(.top, 1)
        }
    }

    private func renameField(_ state: ReadingState) -> some View {
        @Bindable var state = state
        return TextField("Bookmark title", text: $state.renameText)
            .textFieldStyle(.soft)
            .focused($renameFocused)
            .onAppear { renameFocused = true }
            .onSubmit { BookmarkActions.commitRename(row, model: model, tab: tab) }
            .onKeyPress(.escape) {
                state.renaming = nil
                return .handled
            }
            .onChange(of: renameFocused) { _, focused in
                if !focused, state.renaming == row.path { BookmarkActions.commitRename(row, model: model, tab: tab) }
            }
    }

    @ViewBuilder
    private func menu(_ state: ReadingState) -> some View {
        let index = row.path.last ?? 0
        let depth = row.path.count - 1
        Button("Rename") { BookmarkActions.startRename(row, state: state) }
        Button("Set to current page (\(tab.currentPage + 1))") {
            model.applyEdit(tab) { try model.engine.bookmarkSetPage(document: tab.id, path: row.path, page: UInt32(tab.currentPage)) }
        }
        Menu("Style") {
            Toggle("Bold", isOn: Binding(get: { row.bold }, set: { v in
                model.applyEdit(tab) { try model.engine.bookmarkSetStyle(document: tab.id, path: row.path, bold: v, italic: nil) }
            }))
            Toggle("Italic", isOn: Binding(get: { row.italic }, set: { v in
                model.applyEdit(tab) { try model.engine.bookmarkSetStyle(document: tab.id, path: row.path, bold: nil, italic: v) }
            }))
        }
        Menu("Colour") {
            ForEach(BookmarksPanel.swatches.indices, id: \.self) { i in
                let (name, rgb) = BookmarksPanel.swatches[i]
                Button {
                    model.applyEdit(tab) { try model.engine.bookmarkSetColor(document: tab.id, path: row.path, red: rgb[0], green: rgb[1], blue: rgb[2]) }
                } label: {
                    Label { Text(name) } icon: { Image(nsImage: Self.swatch(rgb)) }
                }
            }
            Divider()
            // upstream `swatch_grid`: a full picker, applied once when it closes, and the custom
            // colours picked that way (shared with the comment colour menus).
            Button("Other colour…") {
                let current = row.color.flatMap { c in c.count == 3 ? CommentColor(red: Double(c[0]), green: Double(c[1]), blue: Double(c[2])) : nil }
                BookmarkColorPanel.pick(current) { picked in
                    CommentsStore.shared.rememberColor(picked)
                    setColor(picked)
                }
            }
            let recent = CommentsStore.shared.recentColors
            if !recent.isEmpty {
                Section("Recent colours") {
                    ForEach(recent.indices, id: \.self) { i in
                        let c = recent[i]
                        Button { setColor(c) } label: {
                            Label { Text(Self.hex(c)) } icon: { Image(nsImage: Self.swatch([c.red, c.green, c.blue])) }
                        }
                    }
                }
            }
        }
        Divider()
        Button("Move up") { BookmarkActions.move(row, by: .up, model: model, tab: tab) }.disabled(index == 0)
        Button("Move down") { BookmarkActions.move(row, by: .down, model: model, tab: tab) }.disabled(index + 1 >= row.siblingCount)
        Button("Indent") { BookmarkActions.move(row, by: .indent, model: model, tab: tab) }.disabled(index == 0)
        Button("Outdent") { BookmarkActions.move(row, by: .outdent, model: model, tab: tab) }.disabled(depth == 0)
        Divider()
        Button("Cut") { BookmarkActions.cut(row, model: model, tab: tab) }
        Button("Copy") { BookmarkActions.copy(row, model: model, tab: tab) }
        Button("Paste") { BookmarkActions.paste(model: model, tab: tab, parent: Array(row.path.dropLast()), index: index &+ 1) }
            .disabled(!model.engine.bookmarkCanPaste())
        Divider()
        Button("Delete") { model.applyEdit(tab) { try model.engine.bookmarkDelete(document: tab.id, path: row.path) } }
    }

    private func setColor(_ c: CommentColor) {
        model.applyEdit(tab) { try model.engine.bookmarkSetColor(document: tab.id, path: row.path, red: c.red, green: c.green, blue: c.blue) }
        ReadingStore.state(for: tab).listsRevision += 1
    }

    /// A custom colour's name in the menu, as upstream labels it ("#1A2B3C").
    static func hex(_ c: CommentColor) -> String {
        let byte = { (v: Double) in Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(c.red), byte(c.green), byte(c.blue))
    }

    /// A colour swatch for the Colour menu (menus draw images as given, not as templates).
    static func swatch(_ rgb: [Double]) -> NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            NSColor.separatorColor.setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The bookmark actions (upstream `bookmark_action`), each one undo step.
@MainActor
enum BookmarkActions {
    enum Move { case up, down, indent, outdent }

    /// New "Untitled" bookmark (⌘B) where the reader is: the selection's corner, else the top of
    /// the window (the current page's top when the pages' places are not known); it starts in
    /// rename mode.
    static func add(model: AppModel, tab: DocumentTab) {
        let state = ReadingStore.state(for: tab)
        var page = tab.currentPage
        var x: Float?, y: Float?
        if model.leftPanel != .organize, let place = state.bookmarkPosition(top: state.readingCorner.y, tab: tab) {
            page = place.page
            x = place.x.map { Float($0) }
            y = place.y.map { Float($0) }
        }
        let n = ((try? model.engine.outline(document: tab.id))?.rows.filter { $0.path.count == 1 }.count) ?? 0
        model.applyEdit(tab) { try model.engine.bookmarkAdd(document: tab.id, page: UInt32(page), x: x, y: y) }
        state.listsRevision += 1
        state.renaming = [UInt32(n)]
        state.renameText = String(localized: "Untitled")
        if model.rightPanel != .bookmarks { model.toggleRightPanel(.bookmarks) }
    }

    static func startRename(_ row: BookmarkRow, state: ReadingState) {
        state.renaming = row.path
        state.renameText = row.title
    }

    static func commitRename(_ row: BookmarkRow, model: AppModel, tab: DocumentTab) {
        let state = ReadingStore.state(for: tab)
        guard state.renaming == row.path else { return }
        state.renaming = nil
        let title = state.renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != row.title else { return }
        model.applyEdit(tab) { try model.engine.bookmarkRename(document: tab.id, path: row.path, title: title) }
        state.listsRevision += 1
    }

    static func move(_ row: BookmarkRow, by move: Move, model: AppModel, tab: DocumentTab) {
        guard let last = row.path.last else { return }
        let parent = Array(row.path.dropLast())
        let (toParent, index): ([UInt32], UInt32)
        switch move {
        case .up: (toParent, index) = (parent, last > 0 ? last - 1 : 0)
        case .down: (toParent, index) = (parent, last + 1)
        case .indent: (toParent, index) = (parent + [last > 0 ? last - 1 : 0], UInt32.max)
        case .outdent:
            guard let p = parent.last else { return }
            (toParent, index) = (Array(parent.dropLast()), p + 1)
        }
        model.applyEdit(tab) { try model.engine.bookmarkMove(document: tab.id, from: row.path, toParent: toParent, index: index) }
        ReadingStore.state(for: tab).listsRevision += 1
    }

    @discardableResult
    static func copy(_ row: BookmarkRow, model: AppModel, tab: DocumentTab) -> Bool? {
        do {
            let result = try model.engine.bookmarkCopy(document: tab.id, path: row.path)
            if result.truncated { model.toast(String(localized: "Bookmarks nested too deep to list were left out of the copy.")) }
            return result.truncated
        } catch {
            model.errorMessage = error.localizedDescription
            return nil
        }
    }

    static func cut(_ row: BookmarkRow, model: AppModel, tab: DocumentTab) {
        switch copy(row, model: model, tab: tab) {
        case .some(false):
            model.applyEdit(tab) { try model.engine.bookmarkDelete(document: tab.id, path: row.path) }
        case .some(true):
            model.toast(String(localized: "Bookmarks nested too deep to list could not be copied, so nothing was cut."))
        case .none:
            break
        }
    }

    static func paste(model: AppModel, tab: DocumentTab, parent: [UInt32], index: UInt32) {
        var unmapped: UInt32 = 0
        model.applyEdit(tab) {
            let r = try model.engine.bookmarkPaste(document: tab.id, parent: parent, index: index)
            unmapped = r.unmapped
            return r.summary
        }
        if unmapped == 1 {
            model.toast(String(localized: "1 pasted bookmark points past the last page of this document and has no destination."))
        } else if unmapped > 1 {
            model.toast(String(localized: "\(unmapped) pasted bookmarks point past the last page of this document and have no destination."))
        }
    }

    static func fromStructure(model: AppModel, tab: DocumentTab) {
        if model.rightPanel != .bookmarks { model.toggleRightPanel(.bookmarks) }
        model.applyEdit(tab) { try model.engine.bookmarksFromStructure(document: tab.id) }
    }

    /// Open New bookmarks from text styles (copying must be allowed: the list shows samples).
    static func fromTextStyles(model: AppModel, tab: DocumentTab) {
        guard (try? model.engine.canCopy(document: tab.id)) == true else {
            model.toast(String(localized: "The document's security settings don't allow copying text and images"))
            return
        }
        TextStyleBookmarksSheet.document = tab.id
        model.activeDialog = TextStyleBookmarksSheet.key
    }
}

/// New bookmarks from text styles: a style per bookmark level (upstream `bookmark_styles_ui`).
struct TextStyleBookmarksSheet: View {
    static let key = "navigation.bookmarks_from_text_styles"
    @MainActor static var document: UInt64?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var styles: [TextStyleInfo] = []
    @State private var levels: [Int?] = [nil, nil, nil, nil]
    @State private var loaded = false

    var body: some View {
        DialogScaffold(symbol: Symbols.name(for: "bookmark-plus"), title: String(localized: "New bookmarks from text styles"),
                       subtitle: String(localized: "Makes a bookmark from every line set in a chosen text style."), width: 600) {
            VStack(alignment: .leading, spacing: 12) {
                if loaded, styles.isEmpty {
                    Text("This document has no text to make bookmarks from.").font(Typography.body)
                } else {
                    Text("Every line set in the style chosen for a level becomes a bookmark of that level, under a new first bookmark.")
                        .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        ForEach(0..<4, id: \.self) { level in
                            GridRow {
                                Text("Level \(level + 1)").font(Typography.body)
                                Picker("Level \(level + 1)", selection: binding(level)) {
                                    Text("None").tag(Int?.none)
                                    ForEach(styles.indices, id: \.self) { i in
                                        Text(Self.label(styles[i])).tag(Int?.some(i))
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                                .disabled(level > 0 && levels[level - 1] == nil)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            if loaded, styles.isEmpty {
                DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"), cancel: { close() }, primary: { close() })
            } else {
                DialogButtons(primaryTitle: String(localized: "Create"), primaryEnabled: !chosen.isEmpty,
                              cancel: { close() }, primary: { create() })
            }
        }
        .task {
            guard let id = Self.document else { return }
            let engine = model.engine
            styles = await Task.detached { (try? engine.textStyles(document: id)) ?? [] }.value
            if styles.count > 1 { levels[0] = 0 }
            loaded = true
        }
    }

    private func binding(_ level: Int) -> Binding<Int?> {
        Binding(get: { levels[level] }, set: { v in
            levels[level] = v
            // A level left without a style ends the list.
            if v == nil { for l in (level + 1)..<4 { levels[l] = nil } }
        })
    }

    private var chosen: [UInt32] {
        var out: [UInt32] = []
        for l in levels { guard let l else { break }; out.append(UInt32(l)) }
        return out
    }

    static func label(_ u: TextStyleInfo) -> String {
        var s = String(localized: "\(u.font), \(String(format: "%g", u.size)) pt")
        if u.bold { s += ", " + String(localized: "bold") }
        if u.italic { s += ", " + String(localized: "italic") }
        let lines = u.lines == 1 ? String(localized: "1 line") : String(localized: "\(u.lines) lines")
        let sample = String(u.sample.prefix(40))
        let more = sample.count < u.sample.count ? "…" : ""
        return "\(s) · “\(sample)\(more)” (\(lines))"
    }

    private func create() {
        guard let id = Self.document, let tab = model.tab(id) else { return close() }
        let levels = chosen
        model.applyEdit(tab) { try model.engine.bookmarksFromTextStyles(document: id, levels: levels) }
        if model.rightPanel != .bookmarks { model.toggleRightPanel(.bookmarks) }
        close()
    }

    private func close() {
        model.activeDialog = nil
        dismiss()
    }
}

/// Other colour… for bookmarks: the system colour panel; the colour shown when it closes is applied
/// once (one undo step), as the upstream app's picker applies once.
@MainActor
enum BookmarkColorPanel {
    private static var observer: NSObjectProtocol?
    private static var pending: ((CommentColor) -> Void)?

    static func pick(_ current: CommentColor?, apply: @escaping (CommentColor) -> Void) {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        if let c = current { panel.color = NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: 1) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        pending = apply
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated {
                let ns = NSColorPanel.shared.color.usingColorSpace(.sRGB) ?? NSColorPanel.shared.color
                pending?(CommentColor(red: Double(ns.redComponent), green: Double(ns.greenComponent), blue: Double(ns.blueComponent)))
                pending = nil
                if let o = observer { NotificationCenter.default.removeObserver(o) }
                observer = nil
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }
}
