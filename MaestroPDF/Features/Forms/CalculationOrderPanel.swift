import AppKit
import SwiftUI

/// Prepare a form ▸ Calculation order, a page of the left panel (upstream `calc_order_ui::panel`).
struct CalculationOrderPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ToolsPanelHeader(title: String(localized: "Calculation order")) {
                IconButton("chevron.left", help: "Back to Prepare a form", size: Metrics.headerButton, symbolSize: 12) { model.leftPanel = .tool("form") }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            if let tab = model.activeTab {
                CalculationOrderContent(tab: tab)
            } else {
                Text("Open a document first").font(Typography.body).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Metrics.rowInset)
                Spacer()
            }
        }
    }
}

/// Names in a sentence: "a, b and c", cut with "…" after six.
enum NameList {
    static func sentence(_ list: [String]) -> String {
        switch list.count {
        case 0: return ""
        case 1: return list[0]
        case 7...: return list.prefix(6).joined(separator: ", ") + ", …"
        default: return String(localized: "\(list.dropLast().joined(separator: ", ")) and \(list[list.count - 1])")
        }
    }
}

private struct CalculationOrderContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var tab: DocumentTab
    @State private var dragged: String?
    @State private var dropTarget: Int?

    var body: some View {
        let state = FormsStore.shared.fresh(tab, engine: model.engine)
        if let info = state.calculation(tab, engine: model.engine) {
            if info.rows.isEmpty && info.extra == 0 {
                Text("No field in this form calculates its value yet. Give a field a calculation on the Calculate tab of its properties, and it shows here.")
                    .font(Typography.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Metrics.rowInset)
                Spacer()
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            cards(info, state: state)
                            SectionHeading(title: String(localized: "Order · top calculates first"))
                            VStack(spacing: 0) {
                                ForEach(Array(info.rows.enumerated()), id: \.offset) { k, row in
                                    CalcRowView(tab: tab, state: state, info: info, index: k, row: row, dropTarget: $dropTarget, dragged: $dragged)
                                        .id(row.name)
                                }
                            }
                            Toggle(isOn: Binding(get: { !state.hideLinks }, set: { state.hideLinks = !$0 })) {
                                Text("Links on page").font(Typography.secondary).foregroundStyle(.secondary)
                            }
                            .toggleStyle(.checkbox)
                            .help("Show on the page which fields each field reads")
                            .padding(.top, 8)
                            if info.editable {
                                Text("Drag a field to move it, or select it and press ⌥↑ or ⌥↓.")
                                    .font(Typography.secondary).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, Metrics.rowInset)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: state.selected?.name) { _, name in
                        if let name { withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { reader.scrollTo(name, anchor: .center) } }
                    }
                }
            }
        }
    }

    // Cards

    @ViewBuilder
    private func cards(_ info: FormCalcInfo, state: FormDocState) -> some View {
        if !info.missing.isEmpty {
            CalcCard(kind: .problem) {
                cardTitle("triangle-alert", info.missing.count == 1
                    ? String(localized: "1 formula reads a field the form doesn’t have")
                    : String(localized: "\(info.missing.count) formulas read fields the form doesn’t have"), kind: .problem)
                ForEach(Array(info.missing.prefix(3).enumerated()), id: \.offset) { _, m in
                    cardText(String(localized: "\(m.field) reads \(NameList.sentence(m.names)), which the form doesn’t have."))
                }
                if info.missing.count > 3 {
                    let more = info.missing.count - 3
                    cardText(more == 1 ? String(localized: "1 more formula reads a missing field.") : String(localized: "\(more) more formulas read missing fields."))
                }
                if info.editable, let first = info.missing.first { editFormula(first.field) }
                if info.undoIsOrder { undoButton }
            }
        }
        if info.fixable {
            CalcCard(kind: .warning) {
                cardTitle("triangle-alert", info.late.isEmpty
                    ? String(localized: "The order saved in the PDF needs tidying")
                    : (info.late.count == 1 ? String(localized: "1 field shows an old value") : String(localized: "\(info.late.count) fields show old values")), kind: .warning)
                ForEach(Array(info.late.prefix(3).enumerated()), id: \.offset) { _, l in
                    cardText(String(localized: "\(l.field) calculates before \(NameList.sentence(l.names)), which it reads."))
                }
                if info.late.count > 3 {
                    let more = info.late.count - 3
                    cardText(more == 1 ? String(localized: "1 more field calculates too early.") : String(localized: "\(more) more fields calculate too early."))
                }
                if !info.unlisted.isEmpty {
                    let names = NameList.sentence(info.unlisted)
                    cardText(info.unlisted.count == 1
                        ? String(localized: "\(names) is missing from the order saved in the PDF, so other PDF viewers may not calculate it.")
                        : String(localized: "\(names) are missing from the order saved in the PDF, so other PDF viewers may not calculate them."))
                }
                if info.extra > 0 {
                    cardText(info.extra == 1
                        ? String(localized: "The calculation order has 1 entry that calculates nothing. Fix order removes it.")
                        : String(localized: "The calculation order has \(info.extra) entries that calculate nothing. Fix order removes them."))
                }
                HStack(spacing: 8) {
                    PillButton(title: String(localized: "Fix order"), isPrimary: true) {
                        FormActions.edit(model, tab) { try model.engine.formSetCalculationOrder(document: tab.id, names: info.fixed) }
                    }
                    .controlSize(.small)
                    .disabled(!info.editable)
                    .help("Move only what must move, so every field calculates after the fields it reads.")
                    Text("Moves only what must move").font(Typography.secondary).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }
        } else if info.missing.isEmpty {
            CalcCard(kind: .good) {
                cardTitle("check", info.loops.isEmpty
                    ? String(localized: "Every field calculates after the fields it reads.")
                    : String(localized: "Every field outside a loop calculates after the fields it reads."), kind: .good)
                if info.undoIsOrder { undoButton }
            }
        }
        ForEach(Array(info.loops.prefix(5).enumerated()), id: \.offset) { _, members in
            CalcCard(kind: .problem) {
                cardTitle("rotate-cw", members.count == 1
                    ? String(localized: "\(members[0]) reads its own value")
                    : String(localized: "\(NameList.sentence(members)) read each other"), kind: .problem)
                cardText(String(localized: "No order can fix a loop. Change one of the formulas."))
                if info.editable, let first = members.first { editFormula(first) }
            }
        }
        if !info.built.isEmpty {
            CalcCard(kind: .note) {
                let names = NameList.sentence(info.built)
                cardText(info.built.count == 1
                    ? String(localized: "\(names) builds some field names as it runs, so those reads aren’t checked.")
                    : String(localized: "\(names) build some field names as they run, so those reads aren’t checked."))
            }
        }
    }

    private func cardTitle(_ icon: String, _ title: String, kind: CalcCardKind) -> some View {
        Label {
            Text(title).font(Typography.bodyEmphasis).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(icon: Symbols.name(for: icon))
        }
        .foregroundStyle(kind.tint)
    }

    private func cardText(_ text: String) -> some View {
        Text(text).font(Typography.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func editFormula(_ field: String) -> some View {
        Button(String(localized: "Edit \(field)’s formula")) {
            FormsStore.shared.state(tab).select(WidgetKey(name: field, widget: 0), extend: false)
            FormActions.openProperties(model, tab, name: field, widget: 0, tab: .calculate)
        }
        .buttonStyle(.textLink)
    }

    private var undoButton: some View {
        Button("Undo") { model.run("app.undo") }.buttonStyle(.textLink)
    }
}

enum CalcCardKind {
    case warning, good, problem, note
    var tint: Color {
        switch self {
        case .warning: Palette.warning
        case .good: Palette.success
        case .problem: Palette.danger
        case .note: .secondary
        }
    }
}

/// A tinted, rounded card as wide as the panel, in semantic colours.
struct CalcCard<Content: View>: View {
    let kind: CalcCardKind
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(kind == .note ? Palette.hover.opacity(0.5) : kind.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).strokeBorder(kind == .note ? Palette.separator : kind.tint.opacity(0.35)))
    }
}

/// One calculated field: its step, name, value, formula and what is wrong with it; the arrows
/// move it, and it can be dragged to a new place.
private struct CalcRowView: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let info: FormCalcInfo
    let index: Int
    let row: FormCalcRow
    @Binding var dropTarget: Int?
    @Binding var dragged: String?
    @State private var hovered = false

    var body: some View {
        let selected = state.selected?.name == row.name
        let onPage = state.calcHoverPage.map { $0.name == row.name && $0.object == row.object } ?? false
        HStack(alignment: .center, spacing: 10) {
            Text("\(index + 1)")
                .font(Typography.secondaryEmphasis).monospacedDigit()
                .foregroundStyle(stepText)
                .frame(width: 22, height: 22)
                .background(stepFill, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    if row.script { Chip(text: String(localized: "Script")) }
                    Spacer(minLength: 4)
                    Text(row.value).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(row.tone == .late ? Palette.warning : .primary)
                }
                HStack(spacing: 6) {
                    Text(row.formula).font(Typography.secondary.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let (caption, colour) = caption {
                        Text(caption).font(Typography.sectionHeading).foregroundStyle(colour).lineLimit(1)
                    }
                }
            }
            VStack(spacing: 0) {
                if info.editable, selected || hovered {
                    IconButton(Symbols.name(for: "chevron-up"), help: "Earlier in calculation order", size: 20, symbolSize: 10) { move(to: index - 1) }
                        .disabled(index == 0)
                        .accessibilityLabel(Text("Earlier in calculation order: \(row.name)"))
                    IconButton(Symbols.name(for: "chevron-down"), help: "Later in calculation order", size: 20, symbolSize: 10) { move(to: index + 1) }
                        .disabled(index + 1 >= info.rows.count)
                        .accessibilityLabel(Text("Later in calculation order: \(row.name)"))
                } else {
                    Color.clear.frame(width: 20, height: 40)
                }
            }
            .frame(width: 20)
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 46)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                .fill(selected ? Palette.selectionFill : (hovered || onPage ? Palette.hover.opacity(0.7) : .clear))
        }
        .overlay {
            // A field dragged over this one goes where the line is drawn.
            if dropTarget == index, let from = dragged.flatMap({ d in info.rows.firstIndex { $0.name == d } }), from != index {
                Rectangle().fill(Palette.accent).frame(height: 2).frame(maxHeight: .infinity, alignment: from > index ? .top : .bottom)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onHover { inside in
            hovered = inside
            if inside { state.calcHoverRow = (row.name, row.object) } else if state.calcHoverRow?.name == row.name { state.calcHoverRow = nil }
        }
        .onTapGesture { select() }
        // Assistive input (VoiceOver, Switch Control) activates it like a click.
        .accessibilityAction { select() }
        .help([row.formula, row.explained].filter { !$0.isEmpty }.joined(separator: "\n\n"))
        .draggable(row.name) { Text(row.name).padding(6).background(.regularMaterial, in: Capsule()).onAppear { dragged = row.name } }
        .dropDestination(for: String.self) { items, _ in
            defer { dropTarget = nil; dragged = nil }
            guard info.editable, let name = items.first, let from = info.rows.firstIndex(where: { $0.name == name }) else { return false }
            reorder(from: from, to: index)
            return true
        } isTargeted: { inside in dropTarget = inside ? index : (dropTarget == index ? nil : dropTarget) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(row.value.isEmpty ? "\(index + 1). \(row.name)" : "\(index + 1). \(row.name): \(row.value)"))
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private var caption: (String, Color)? {
        switch row.tone {
        case .missing: (String(localized: "Missing field"), Palette.danger)
        case .loop: (String(localized: "Loop"), Palette.danger)
        case .late: (String(localized: "Too early"), Palette.warning)
        case .ok where !row.listed: (String(localized: "Not in order"), Palette.warning)
        case .ok where row.builtNames: (String(localized: "Unchecked reads"), .secondary)
        case .ok: nil
        }
    }

    private var stepFill: Color {
        switch row.tone {
        case .ok: Palette.hover
        case .late: Palette.warning.opacity(0.2)
        case .loop, .missing: Palette.danger.opacity(0.18)
        }
    }

    private var stepText: Color {
        switch row.tone {
        case .ok: .primary
        case .late: Palette.warning
        case .loop, .missing: Palette.danger
        }
    }

    private func move(to: Int) {
        reorder(from: index, to: to)
    }

    private func reorder(from: Int, to: Int) {
        var names = info.rows.map(\.name)
        guard from != to, names.indices.contains(from), names.indices.contains(to) else { return }
        let name = names.remove(at: from)
        names.insert(name, at: to)
        FormActions.edit(model, tab) { try model.engine.formSetCalculationOrder(document: tab.id, names: names) }
    }

    /// Select the field and show where it is.
    private func select() {
        state.select(WidgetKey(name: row.name, widget: 0), extend: false)
        if let f = state.field(row.name), let w = f.widgets.first, let page = w.page, let rect = w.view {
            FormActions.flash(tab, page: Int(page), rect: rect)
        }
    }
}
