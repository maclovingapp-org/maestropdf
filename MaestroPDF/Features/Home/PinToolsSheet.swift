import SwiftUI

/// Dialog keys this area presents through `AppModel.activeDialog`.
enum HomeDialogs {
    static let pinTools = "home.pin_tools"
    static let createImages = "create.images"
    static let combineUnlock = "combine.unlock"
}

/// "Pin tools to Home" (`dialogs.rs` 1603-1685): every tool group with its blurb and a
/// Pin / Pinned button; a search narrows the list by label, blurb or id.
struct PinToolsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    private func blurb(_ g: ToolGroupInfo) -> String {
        g.sections.first.map { $0.items.prefix(4).map(\.label).joined(separator: " • ") } ?? ""
    }

    private var groups: [ToolGroupInfo] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return model.toolGroups }
        return model.toolGroups.filter { g in
            g.label.lowercased().contains(q) || blurb(g).lowercased().contains(q) || g.id.lowercased().contains(q)
        }
    }

    var body: some View {
        DialogScaffold(symbol: "pin", title: String(localized: "Pin tools to Home"),
                       subtitle: String(localized: "Select tools to display on your Home page for quick access."), width: 540) {
            VStack(spacing: 0) {
                BarSearchField(text: $search, prompt: String(localized: "Search tools…"), height: 30, focus: $searchFocused)
                    .padding(.horizontal, DialogMetrics.inset)
                    .padding(.bottom, 12)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(groups, id: \.id) { g in
                            PinToolRow(group: g, blurb: blurb(g))
                        }
                    }
                    .padding(.horizontal, DialogMetrics.inset - 8)
                    .padding(.vertical, 8)
                }
                .frame(height: 380)
            }
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Done"), cancel: { dismiss() }, primary: { dismiss() })
        }
        .onKeyPress(.escape) {
            if !search.isEmpty { search = ""; return .handled }
            dismiss()
            return .handled
        }
        .onAppear { searchFocused = true }
    }
}

private struct PinToolRow: View {
    @Environment(AppModel.self) private var model
    let group: ToolGroupInfo
    let blurb: String
    @State private var isHovered = false

    var body: some View {
        let pinned = model.isToolPinned(group.id)
        HStack(spacing: 10) {
            PastelIcon(symbol: Symbols.name(for: group.icon), pastel: .hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue), size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(group.label).font(Typography.bodyEmphasis).lineLimit(1)
                Text(blurb).font(Typography.secondary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Group {
                if pinned {
                    Button { model.togglePinTool(group.id) } label: { Text("Pinned").frame(minWidth: 52) }
                        .buttonStyle(.pillPrimary)
                } else {
                    Button { model.togglePinTool(group.id) } label: { Text("Pin").frame(minWidth: 52) }
                        .buttonStyle(.pill)
                }
            }
            .help(pinned ? "Unpin from Home" : "Pin to Home")
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(isHovered ? Palette.hover.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onTapGesture { model.togglePinTool(group.id) }
        // Assistive input (VoiceOver, Switch Control) activates it like a click.
        .accessibilityAction { model.togglePinTool(group.id) }
        .trackingHover($isHovered)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(pinned ? [.isButton, .isSelected] : .isButton)
    }
}
