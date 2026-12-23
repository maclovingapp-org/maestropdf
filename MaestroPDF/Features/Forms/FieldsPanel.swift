import AppKit
import SwiftUI

/// The Fields panel: fields by page, in tab order. While a form is prepared, each field moves
/// earlier or later in its page's tab order (upstream `panels/right.rs::fields`).
struct FieldsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if let tab = model.activeTab {
                FieldsPanelContent(tab: tab)
            } else {
                InspectorHeader(title: RightPanel.fields.title)
                EmptyStateView(symbol: Symbols.name(for: "text-cursor-input"), message: String(localized: "This document has no form fields."))
                Spacer()
            }
        }
    }
}

private struct FieldsPanelContent: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @State private var groups: [FormPanelGroup] = []

    var body: some View {
        let store = FormsStore.shared
        let state = store.fresh(tab, engine: model.engine)
        let preparing = store.isPreparing(model)
        let count = groups.reduce(0) { $0 + $1.rows.count }
        VStack(spacing: 0) {
            InspectorHeader(title: RightPanel.fields.title, count: count > 0 ? "\(count)" : nil)
            if count == 0 {
                EmptyStateView(symbol: Symbols.name(for: "text-cursor-input"), message: String(localized: "This document has no form fields."))
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if preparing {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tab order: move a field with its arrows.")
                                Text("Shift- or Ctrl/Command-click to select several fields.")
                            }
                            .font(Typography.secondary)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Text("\(state.selectedNames.count) selected").font(Typography.body)
                                Spacer()
                                Button("Properties…") {
                                    if let s = state.selected { FormActions.openProperties(model, tab, name: s.name, widget: s.widget) }
                                }
                                .controlSize(.small)
                                .disabled(state.selectedNames.isEmpty)
                            }
                            .padding(.vertical, 6)
                        }
                        // One flat list with ids unique across pages (a lazy stack flattens nested
                        // ForEach, and repeated ids there leave rows undrawn).
                        ForEach(items, id: \.id) { item in
                            switch item.content {
                            case .heading(let label):
                                SectionHeading(title: label.map { String(localized: "Page \($0)") } ?? String(localized: "Unplaced"))
                            case .row(let row):
                                FieldRow(tab: tab, state: state, row: row, preparing: preparing)
                            }
                        }
                    }
                    .padding(.horizontal, Metrics.panelPadding - 6)
                    .padding(.bottom, 16)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: tab.revision) { _, _ in reload() }
        .onChange(of: tab.id) { _, _ in reload() }
    }

    private struct Item {
        enum Content { case heading(String?), row(FormPanelRow) }
        let id: String
        let content: Content
    }

    private var items: [Item] {
        var out: [Item] = []
        for (g, group) in groups.enumerated() {
            out.append(Item(id: "h\(g)", content: .heading(group.pageLabel)))
            for (r, row) in group.rows.enumerated() { out.append(Item(id: "r\(g).\(r)", content: .row(row))) }
        }
        return out
    }

    private func reload() {
        groups = (try? model.engine.formPanel(document: tab.id)) ?? []
    }
}

private struct FieldRow: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let row: FormPanelRow
    let preparing: Bool
    @State private var hovered = false

    private var key: WidgetKey? { row.widget.map { WidgetKey(name: row.name, widget: Int($0)) } }

    var body: some View {
        let selected = key.map(state.isSelected) ?? false
        let arrows = preparing && row.page != nil
        HStack(spacing: Metrics.rowIconGap) {
            PastelIcon(symbol: Symbols.name(for: row.kind?.icon ?? "square"), pastel: .lilac, size: 22)
            Text(row.name)
                .font(selected ? Typography.bodyEmphasis : Typography.body)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let value = row.value, !value.isEmpty {
                Text(value.count > 18 ? String(value.prefix(17)) + "…" : value)
                    .font(Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if arrows {
                HStack(spacing: 0) {
                    IconButton(Symbols.name(for: "chevron-up"), help: "Earlier in tab order", size: 22, symbolSize: 11) { move(earlier: true) }
                        .accessibilityLabel(Text("Earlier in tab order: \(row.name)"))
                    IconButton(Symbols.name(for: "chevron-down"), help: "Later in tab order", size: 22, symbolSize: 11) { move(earlier: false) }
                        .accessibilityLabel(Text("Later in tab order: \(row.name)"))
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 30)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                .fill(selected ? Palette.selectionFill : (hovered ? Palette.hover.opacity(0.7) : .clear))
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .trackingHover($hovered)
        .onTapGesture(count: 2) {
            guard preparing, let key, !NSEvent.modifierFlags.contains(.shift), !NSEvent.modifierFlags.contains(.command) else { return }
            if !state.isSelected(key) { state.select(key, extend: false) }
            FormActions.openProperties(model, tab, name: key.name, widget: key.widget)
        }
        .simultaneousGesture(TapGesture().onEnded {
            if preparing, let key {
                let flags = NSEvent.modifierFlags
                state.select(key, extend: flags.contains(.shift) || flags.contains(.command))
            }
            if let page = row.page, let rect = row.flash { FormActions.flash(tab, page: Int(page), rect: rect) }
        })
        .help(row.tip)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func move(earlier: Bool) {
        FormActions.edit(model, tab) { try model.engine.formMoveInTabOrder(document: tab.id, name: row.name, earlier: earlier) }
    }
}
