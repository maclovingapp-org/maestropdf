import SwiftUI

/// Shared Field Properties (upstream `tools/bulk_fields.rs`): several selected fields edited
/// together; only the ticked properties change.
struct SharedFieldPropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .general

    enum Tab: String, CaseIterable, Identifiable, Hashable {
        case general, appearance, options
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .appearance: String(localized: "Appearance")
            case .options: String(localized: "Options")
            }
        }
    }

    var body: some View {
        let store = FormsStore.shared
        if let current = store.bulkDraft {
            let d = Binding(get: { store.bulkDraft ?? current }, set: { store.bulkDraft = $0 })
            let tabs = Tab.allCases.filter { $0 != .options || current.textFields || current.choiceFields || current.checkFields }
            DialogScaffold(symbol: "square.stack.3d.up", title: String(localized: "Shared field properties"),
                           subtitle: String(localized: "Change the checked properties on every selected field at once."), width: 600) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(current.names.count) fields selected").font(Typography.bodyEmphasis)
                    Text("Only checked properties will change. Mixed means the selected fields have different values.")
                        .font(Typography.secondary).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    CapsuleSelector(items: tabs, selection: $tab, trackHeight: 30) { Text($0.title) }
                        .padding(.top, 4)
                    Divider()
                    ScrollView {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                            switch tab {
                            case .general: general(d)
                            case .appearance: appearance(d)
                            case .options: options(d)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        footnote(current)
                    }
                    .frame(minHeight: 240, maxHeight: 430)
                    if let error = store.bulkError {
                        Text(error).font(Typography.body)
                    }
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            } footer: {
                DialogButtons(primaryTitle: String(localized: "OK"), cancel: { close() }, primary: { apply() })
            }
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
        }
    }

    // Rows: an apply check box, an editor (enabled while ticked) and a "Mixed" marker.

    private func row<Editor: View>(_ label: LocalizedStringKey, apply: Binding<Bool>, mixed: Bool, @ViewBuilder editor: () -> Editor) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Toggle(label, isOn: apply).toggleStyle(.checkbox)
            editor().disabled(!apply.wrappedValue)
            Text(mixed ? "Mixed" : "").font(Typography.secondary).foregroundStyle(.secondary)
        }
    }

    private func yesNo(_ label: LocalizedStringKey, _ c: Binding<FormChangeBool>) -> some View {
        row(label, apply: c.apply, mixed: c.wrappedValue.mixed) {
            Picker(label, selection: c.value) {
                Text("Yes").tag(true)
                Text("No").tag(false)
            }
            .labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private func general(_ d: Binding<FormBulkDraft>) -> some View {
        row("Tooltip:", apply: d.tooltip.apply, mixed: d.wrappedValue.tooltip.mixed) {
            TextField("Tooltip", text: d.tooltip.value).textFieldStyle(.soft).frame(width: 280).labelsHidden()
        }
        yesNo("Read Only", d.readOnly)
        yesNo("Required", d.required)
        yesNo("Locked", d.locked)
    }

    @ViewBuilder private func appearance(_ d: Binding<FormBulkDraft>) -> some View {
        let v = d.wrappedValue
        if v.textAppearance {
            row("Font Size:", apply: d.fontSize.apply, mixed: v.fontSize.mixed) { PointsField(value: d.fontSize.value, range: 0...100, step: 0.25) }
            row("Font:", apply: d.font.apply, mixed: v.font.mixed) {
                Picker("Font:", selection: d.font.value) {
                    ForEach(FormFont.all, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
                .help(v.font.apply ? v.font.value.title : v.fontLabel)
            }
            row("Text Color:", apply: d.text.apply, mixed: v.text.mixed) { FieldSwatches(current: v.text.value) { d.wrappedValue.text.value = $0 } }
        }
        row("Border Color:", apply: d.border.apply, mixed: v.border.mixed) { colour(d.border.value) }
        row("Fill Color:", apply: d.fill.apply, mixed: v.fill.mixed) { colour(d.fill.value) }
        row("Line Thickness:", apply: d.width.apply, mixed: v.width.mixed) { PointsField(value: d.width.value, range: 0...12, step: 0.25) }
        row("Line Style:", apply: d.style.apply, mixed: v.style.mixed) {
            Picker("Line Style:", selection: d.style.value) {
                ForEach(FormBorderStyle.all, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
    }

    private func colour(_ value: Binding<FormColor?>) -> some View {
        HStack {
            Toggle("No color", isOn: Binding(get: { value.wrappedValue == nil }, set: { value.wrappedValue = $0 ? nil : FormColor(red: 0, green: 0, blue: 0) })).toggleStyle(.checkbox)
            FieldSwatches(current: value.wrappedValue) { value.wrappedValue = $0 }
        }
    }

    @ViewBuilder private func options(_ d: Binding<FormBulkDraft>) -> some View {
        let v = d.wrappedValue
        if v.textFields || v.choiceFields {
            row("Alignment:", apply: d.align.apply, mixed: v.align.mixed) {
                Picker("Alignment:", selection: Binding(get: { Int(d.wrappedValue.align.value.rounded()) }, set: { d.wrappedValue.align.value = Double($0) })) {
                    Text("Left").tag(0)
                    Text("Center").tag(1)
                    Text("Right").tag(2)
                }
                .labelsHidden().fixedSize()
            }
        }
        if v.textFields {
            yesNo("Multi-line", d.multiline)
            row("Character limit:", apply: d.maxLength.apply, mixed: v.maxLength.mixed) { PointsField(value: d.maxLength.value, range: 0...1_000_000, suffix: "", step: 1) }
        }
        if v.checkFields {
            row("Button Style:", apply: d.checkStyle.apply, mixed: v.checkStyle.mixed) {
                Picker("Button Style:", selection: d.checkStyle.value) {
                    ForEach(FormCheckStyle.all, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
        ForEach(Array(v.flags.enumerated()), id: \.offset) { i, flag in
            yesNo(LocalizedStringKey(flag.label), d.flags[i].change)
        }
    }

    @ViewBuilder private func footnote(_ v: FormBulkDraft) -> some View {
        let note: LocalizedStringKey? = switch tab {
        case .appearance where v.textAppearance: "Font size 0 uses automatic sizing."
        case .options where v.textFields: "Character limit 0 means no limit. A comb of characters needs a limit."
        case .general: "To change locked fields, also set Locked to No."
        default: nil
        }
        if let note {
            Text(note).font(Typography.secondary).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        }
    }

    private func close() {
        FormsStore.shared.bulkDraft = nil
        FormsStore.shared.bulkError = nil
        model.activeDialog = nil
        dismiss()
    }

    private func apply() {
        let store = FormsStore.shared
        guard let tab = model.activeTab, let draft = store.bulkDraft else { return close() }
        do {
            let summary = try model.engine.formApplyBulkDraft(document: tab.id, draft: draft)
            tab.update(summary)
            model.refreshCommands()
            store.state(tab).invalidate()
            close()
        } catch {
            store.bulkError = error.localizedDescription
        }
    }
}

/// Duplicate Field: copy a field onto all pages or a range (upstream `dialog_duplicate_field`).
struct DuplicateFieldSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var all = true
    @State private var from = 1
    @State private var to = 1

    var body: some View {
        let name = FormsStore.shared.duplicateName ?? ""
        let pages = max(model.activeTab?.pageCount ?? 1, 1)
        DialogScaffold(symbol: "plus.square.on.square", title: String(localized: "Duplicate field"),
                       subtitle: String(localized: "Copy this field to the same place on other pages."), width: 380) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Duplicate “\(name)” onto:")
                Picker("Pages", selection: $all) {
                    Text("All pages").tag(true)
                    HStack {
                        Text("From")
                        TextField("From", value: $from, format: .number).textFieldStyle(.soft).frame(width: 56).disabled(all)
                        Text("to")
                        TextField("To", value: $to, format: .number).textFieldStyle(.soft).frame(width: 56).disabled(all)
                        Text("of \(pages)")
                    }
                    .tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { close() }, primary: {
                let a = min(max(from, 1), pages), b = min(max(to, a), pages)
                let list = all ? Array(0..<pages) : Array((a - 1)..<b)
                if let tab = model.activeTab {
                    FormActions.edit(model, tab) { try model.engine.formDuplicateField(document: tab.id, name: name, pages: list.map { UInt32($0) }) }
                }
                close()
            })
        }
        .onAppear {
            from = (model.activeTab?.currentPage ?? 0) + 1
            to = from
        }
        .onChange(of: from) { _, new in if to < new { to = new } }
    }

    private func close() {
        FormsStore.shared.duplicateName = nil
        model.activeDialog = nil
        dismiss()
    }
}
