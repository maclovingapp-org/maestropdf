import SwiftUI

/// The left tools pane: All tools, a tool's panel, Organize or Calculation order.
struct ToolsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            switch model.leftPanel {
            case .allTools:
                AllToolsPanel()
            case .tool(let id):
                if let custom = model.router.toolPanels[id] { custom() } else { ToolDetailPanel(groupID: id) }
            case .organize:
                if let custom = model.router.toolPanels["organize"] { custom() } else { ToolDetailPanel(groupID: "organize") }
            case .calculationOrder:
                if let custom = model.router.toolPanels["calculation_order"] { custom() } else { ToolDetailPanel(groupID: "form") }
            }
        }
    }
}

/// The header for every left panel: optional back/expand button, title, close.
struct ToolsPanelHeader<Lead: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    @ViewBuilder var lead: Lead

    var body: some View {
        PanelHeader(title: title, leading: { lead }) {
            IconButton("xmark", help: "Close panel", size: Metrics.headerButton, symbolSize: 12) { model.leftOpen = false }
        }
        .padding(.horizontal, Metrics.rowInset)
    }
}

extension ToolsPanelHeader where Lead == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

/// A back button to All tools for tool panels.
struct BackToAllToolsButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        IconButton("chevron.left", help: "Back to all tools", size: Metrics.headerButton, symbolSize: 12) {
            model.leftPanel = .allTools
            model.switchMode(.allTools)
        }
    }
}

// MARK: - All tools

struct AllToolsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var filter = ""

    var body: some View {
        let shown = model.toolGroups.filter(matches)
        let filtering = !filter.trimmingCharacters(in: .whitespaces).isEmpty
        VStack(spacing: 0) {
            ToolsPanelHeader(title: String(localized: "All tools"))
            Divider().padding(.horizontal, Metrics.rowInset)
            if model.toolGroups.count > PanelFilterField.threshold { PanelFilterField(text: $filter) }
            // Every tool, no "View more": the panel grows with its rows and scrolls when the window
            // is shorter (owner request, 2026-11-21).
            HuggingScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // The tools opened last, so a repeat job is one click.
                    let recent = model.recentTools.compactMap { model.group($0) }
                    if !recent.isEmpty, !filtering {
                        SectionHeading(title: String(localized: "Recently used")).padding(.horizontal, 6)
                        ForEach(recent, id: \.id) { group in
                            ToolGroupRow(group: group).dissolvesAtEdge()
                        }
                        Divider().padding(.horizontal, 6).padding(.vertical, 6)
                        SectionHeading(title: String(localized: "All tools")).padding(.horizontal, 6)
                    }
                    ForEach(shown, id: \.id) { group in
                        ToolGroupRow(group: group).dissolvesAtEdge()
                    }
                    if shown.isEmpty { NoFilterMatches() }
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.vertical, 8)
            }
        }
    }

    /// A tool matches by its name or the name of any of its commands.
    private func matches(_ group: ToolGroupInfo) -> Bool {
        PanelFilterField.matches(group.label, filter)
            || group.sections.contains { $0.items.contains { PanelFilterField.matches($0.label, filter) } }
    }
}

/// One tool group row with its badge or planned hint and a pin toggle on hover.
struct ToolGroupRow: View {
    @Environment(AppModel.self) private var model
    let group: ToolGroupInfo
    @State private var isHovered = false

    var body: some View {
        let pinned = model.pinnedTools.contains(group.id)
        Button {
            model.selectTool(group.id)
        } label: {
            CompactRow(symbol: Symbols.name(for: group.icon), tint: Pastel.hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue), title: group.label) {
                if let badge = group.badge {
                    Chip(text: badge, fill: Pastel.mint.fill, foreground: .black)
                } else if case .planned(let milestone) = group.availability, isHovered {
                    Text("Planned · \(milestone)").font(Typography.secondary).foregroundStyle(.tertiary)
                }
                if pinned || isHovered {
                    Button { model.togglePin(group.id) } label: {
                        Image(icon: pinned ? "pin.fill" : "pin")
                            .font(.system(size: 11))
                            .foregroundStyle(pinned ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.tertiary))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(IconButtonStyle())
                    .help(pinned ? "Unpin from Home" : "Pin to Home")
                    .accessibilityLabel(pinned ? "Unpin \(group.label) from Home" : "Pin \(group.label) to Home")
                }
            }
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .help(availabilityHelp)
    }

    private var availabilityHelp: String {
        switch group.availability {
        case .ready: String(localized: "Available")
        case .planned(let m): String(localized: "Planned for milestone \(m) — open to see what it will include")
        case .provider: String(localized: "Optional: needs an AI provider you configure")
        }
    }
}

// MARK: - Tool detail

/// The generic panel for a catalogue group: its sections and items. Areas replace it with custom
/// panels where upstream has them (Edit, Measure, Stamps, Fill & Sign…).
struct ToolDetailPanel: View {
    @Environment(AppModel.self) private var model
    let groupID: String
    @State private var filter = ""

    var body: some View {
        let group = model.group(groupID)
        VStack(spacing: 0) {
            ToolsPanelHeader(title: group?.label ?? groupID) {
                if model.mode == .allTools || model.mode == .read { BackToAllToolsButton() }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            let items = (group?.sections ?? []).flatMap(\.items)
            if items.count > PanelFilterField.threshold { PanelFilterField(text: $filter) }
            HuggingScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if case .planned(let milestone) = group?.availability {
                        Text("Coming in milestone \(milestone). Items marked Ready work today.")
                            .font(Typography.secondary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .pastel(.cyan, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                            .padding(.bottom, 6)
                    }
                    ForEach(group?.sections ?? [], id: \.title) { section in
                        let rows = section.items.filter { PanelFilterField.matches($0.label, filter) }
                        if !rows.isEmpty {
                            if !section.title.isEmpty { SectionHeading(title: section.title).padding(.horizontal, 6) }
                            ForEach(rows, id: \.command) { item in
                                ToolItemRow(item: item, hue: group.map { Pastel.hue(red: $0.hueRed, green: $0.hueGreen, blue: $0.hueBlue) })
                            }
                        }
                    }
                    if !items.isEmpty, !items.contains(where: { PanelFilterField.matches($0.label, filter) }) { NoFilterMatches() }
                }
                .padding(.horizontal, Metrics.rowInset - 6)
                .padding(.vertical, 8)
            }
        }
    }
}

struct ToolItemRow: View {
    @Environment(AppModel.self) private var model
    let item: ToolItemInfo
    var hue: Pastel?

    var body: some View {
        let ready = isReady
        if item.actions.count > 1 {
            Menu {
                ForEach(item.actions, id: \.self) { action in
                    Button(model.command(action)?.label ?? action) { model.run(action) }
                        .disabled(!model.isEnabled(action))
                }
            } label: {
                row(ready: ready) { Image(icon: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        } else {
            Button { model.run(item.command) } label: { row(ready: ready) { EmptyView() } }
                .buttonStyle(.plain)
                .disabled(!ready)
        }
    }

    private func row<Accessory: View>(ready: Bool, @ViewBuilder accessory: () -> Accessory) -> some View {
        CompactRow(symbol: Symbols.name(for: item.icon), tint: ready ? hue : nil, title: item.label, isDimmed: !ready) {
            accessory()
            chip
        }
    }

    private var isReady: Bool {
        if case .ready = item.availability { return true }
        return false
    }

    @ViewBuilder private var chip: some View {
        switch item.availability {
        case .ready: EmptyView()
        case .planned(let m): Chip(text: m)
        case .provider: Chip(text: "AI")
        }
    }
}

// MARK: - Expanded All tools

/// All tools filling the workspace, by category, with search.
struct AllToolsFullView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("All tools").font(Typography.hero)
                Spacer()
                IconButton("arrow.down.right.and.arrow.up.left", help: "Collapse all tools") { model.allToolsExpanded = false }
                    .keyboardShortcut(.cancelAction)
            }
            BarSearchField(text: $query, prompt: String(localized: "Search tools and commands…"), focus: $searchFocused)
                .frame(maxWidth: 520)
                .padding(.top, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(model.toolCategories, id: \.label) { category in
                        let groups = category.groups.compactMap(model.group).filter(matches)
                        if !groups.isEmpty {
                            Text(category.label).font(Typography.title)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148, maximum: 180), spacing: 14)], alignment: .leading, spacing: 14) {
                                ForEach(groups, id: \.id) { ToolTile(group: $0, query: query) }
                            }
                        }
                    }
                    if model.toolCategories.allSatisfy({ $0.groups.compactMap(model.group).filter(matches).isEmpty }) {
                        Text("No tools match your search.").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 20)
            }
        }
        .padding(.horizontal, 36)
        .padding(.top, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { searchFocused = true }
    }

    private func matches(_ group: ToolGroupInfo) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        return group.label.lowercased().contains(q) || group.sections.contains { $0.items.contains { $0.label.lowercased().contains(q) } }
    }
}

struct ToolTile: View {
    @Environment(AppModel.self) private var model
    let group: ToolGroupInfo
    let query: String
    @State private var isHovered = false

    var body: some View {
        Button {
            model.selectTool(group.id)
        } label: {
            VStack(spacing: 6) {
                PastelIcon(symbol: Symbols.name(for: group.icon), pastel: .hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue), size: 42)
                Text(group.label).font(Typography.bodyMedium).multilineTextAlignment(.center).lineLimit(2)
                    .foregroundStyle(isReady ? .primary : .secondary)
                Text(note).font(Typography.secondary).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 118)
            .background(Palette.content, in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .shadow(color: .black.opacity(isHovered ? 0.16 : 0), radius: 10, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .animation(Motion.hover, value: isHovered)
    }

    private var isReady: Bool {
        if case .ready = group.availability { return true }
        return false
    }

    private var note: String {
        let q = query.lowercased()
        if !q.isEmpty {
            let hits = group.sections.flatMap(\.items).filter { $0.label.lowercased().contains(q) }.prefix(2).map(\.label)
            if !hits.isEmpty { return hits.joined(separator: ", ") }
        }
        switch group.availability {
        case .ready: return group.badge ?? ""
        case .planned(let m): return String(localized: "Planned · \(m)")
        case .provider: return group.badge ?? String(localized: "Optional")
        }
    }
}
