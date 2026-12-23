import SwiftUI

/// Keyboard shortcuts (upstream `dialog_shortcuts`, dialogs.rs:1497-1552): every registered
/// command with a shortcut, then the keys the document view handles itself.
struct ShortcutsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    struct Row: Identifiable, Equatable {
        let keys: String
        let action: String
        /// The section it is listed under (the menu it belongs to, or a kind of key).
        var group: String = Group.other
        var id: String { keys + action }
    }

    enum Group {
        static let file = String(localized: "File")
        static let edit = String(localized: "Edit")
        static let view = String(localized: "View")
        static let navigate = String(localized: "Navigate")
        static let pages = String(localized: "Pages")
        static let selection = String(localized: "Selection")
        static let tools = String(localized: "Tools")
        static let organize = String(localized: "Organize")
        static let help = String(localized: "Help")
        static let other = String(localized: "Other")
        static let order = [file, edit, view, navigate, pages, selection, tools, organize, help, other]
    }

    /// The fixed rows after the registry's (the upstream app's keys, macOS notation).
    static let viewRows: [Row] = [
        Row(keys: "⌘G / ⇧⌘G", action: String(localized: "Next / previous match"), group: Group.navigate),
        Row(keys: "⌘C", action: String(localized: "Copy selected text"), group: Group.selection),
        Row(keys: String(localized: "Double-click"), action: String(localized: "Select a word"), group: Group.selection),
        Row(keys: "Esc", action: String(localized: "Clear selection / close find"), group: Group.selection),
        Row(keys: "⌘1", action: String(localized: "Actual size"), group: Group.view),
        Row(keys: "⌘0", action: String(localized: "Zoom to page level"), group: Group.view),
        Row(keys: "⌘2", action: String(localized: "Fit to width"), group: Group.view),
        Row(keys: "⌘+ / ⌘−", action: String(localized: "Zoom in / out (also pinch or ⌘-scroll)"), group: Group.view),
        Row(keys: "⇧⌘+ / ⇧⌘−", action: String(localized: "Rotate view"), group: Group.view),
        Row(keys: "Home / End", action: String(localized: "First / last page"), group: Group.navigate),
        Row(keys: "← / →, ⌘← / ⌘→", action: String(localized: "Previous / next page"), group: Group.navigate),
        Row(keys: "⌥← / ⌥→", action: String(localized: "Previous view") + " / " + String(localized: "Next view"), group: Group.navigate),
        Row(keys: "V", action: String(localized: "Select (V)"), group: Group.tools),
        Row(keys: String(localized: "H / Space (hold)"), action: String(localized: "Hand (H)"), group: Group.tools),
        Row(keys: "Delete", action: String(localized: "Delete selected pages (Organize)"), group: Group.organize),
        Row(keys: "⌘A", action: String(localized: "Select all pages (Organize)"), group: Group.organize),
    ]

    static func rows(_ commands: [CommandInfo]) -> [Row] {
        let registered = commands.compactMap { c -> Row? in
            guard let s = c.shortcut else { return nil }
            var label = c.label
            while label.hasSuffix("…") { label.removeLast() }
            let group = c.menu.map { String(localized: String.LocalizationValue($0)) } ?? Group.tools
            return Row(keys: keyLabel(s), action: label, group: group)
        }
        return registered + viewRows
    }

    /// The rows matching `query` (in the action or the keys), by section in a fixed order.
    static func sections(_ rows: [Row], query: String) -> [(group: String, rows: [Row])] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let matching = q.isEmpty ? rows : rows.filter { $0.action.localizedCaseInsensitiveContains(q) || $0.keys.localizedCaseInsensitiveContains(q) }
        let groups = Dictionary(grouping: matching, by: \.group)
        let known = Group.order.filter { groups[$0] != nil }
        let extra = groups.keys.filter { !Group.order.contains($0) }.sorted()
        return (known + extra).compactMap { name in groups[name].map { (name, $0) } }
    }

    /// ⌃⇧⌘ then the key, named the Mac way (⇥, ←, ⌫…).
    static func keyLabel(_ s: ShortcutInfo) -> String {
        let names = ["Tab": "⇥", "Left": "←", "Right": "→", "Up": "↑", "Down": "↓", "Delete": "⌫", "Backspace": "⌫", "Escape": "Esc",
                     "Enter": "↩", "Return": "↩", "Space": "Space", "PageUp": "⇞", "PageDown": "⇟", "Home": "↖", "End": "↘"]
        var out = ""
        if s.control { out += "⌃" }
        if s.shift { out += "⇧" }
        if s.command { out += "⌘" }
        return out + (names[s.key] ?? (s.key.count == 1 ? s.key.uppercased() : s.key))
    }

    var body: some View {
        let sections = Self.sections(Self.rows(model.commands), query: query)
        DialogScaffold(symbol: "keyboard", title: String(localized: "Keyboard shortcuts"),
                       subtitle: String(localized: "Every shortcut in Maestro PDF. Type to find one."), width: 600) {
            VStack(spacing: 0) {
                BarSearchField(text: $query, prompt: String(localized: "Find a shortcut"), height: 30, focus: $searchFocused)
                    .padding(.horizontal, DialogMetrics.inset)
                    .padding(.bottom, 12)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(sections, id: \.group) { section in
                            ShortcutSection(title: section.group, rows: section.rows)
                        }
                        if sections.isEmpty {
                            Text("No shortcuts match “\(query)”.")
                                .font(Typography.body)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        }
                    }
                    .padding(DialogMetrics.inset)
                }
                .frame(height: 440)
                .background(Palette.window)
            }
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Done"), cancel: { dismiss() }, primary: { dismiss() })
        }
        .onKeyPress(.escape) {
            if !query.isEmpty { query = ""; return .handled }
            dismiss()
            return .handled
        }
        .task {
            try? await Task.sleep(for: .milliseconds(60))
            searchFocused = true
        }
    }
}

/// One group of shortcuts: a heading, then a card of rows (the action, its keys at the right).
private struct ShortcutSection: View {
    let title: String
    let rows: [ShortcutsSheet.Row]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Typography.sectionHeading)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 12) {
                        Text(row.action)
                            .font(Typography.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        KeyCombo(keys: row.keys)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .overlay(alignment: .top) {
                        if index > 0 { Divider().padding(.leading, 12) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).strokeBorder(Palette.separator.opacity(0.6)))
        }
    }
}
