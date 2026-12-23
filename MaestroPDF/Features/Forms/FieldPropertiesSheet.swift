import SwiftUI

/// Field Properties' tabs (upstream `FieldTab`).
enum FieldPropertiesTab: String, CaseIterable, Identifiable, Hashable {
    case general, appearance, position, options, format, validate, calculate, actions
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .appearance: String(localized: "Appearance")
        case .position: String(localized: "Position")
        case .options: String(localized: "Options")
        case .format: String(localized: "Format")
        case .validate: String(localized: "Validate")
        case .calculate: String(localized: "Calculate")
        case .actions: String(localized: "Actions")
        }
    }

    /// The tabs a field kind has (upstream `FieldDraft::tabs`).
    static func tabs(for kind: FormFieldType) -> [FieldPropertiesTab] {
        var t: [FieldPropertiesTab] = [.general, .appearance, .position]
        if kind != .signature { t.append(.options) }
        if kind == .text || kind == .combo { t += [.format, .validate, .calculate] }
        t.append(.actions)
        return t
    }
}

/// Field Properties (upstream `prepare/properties.rs`): one field's properties by tab; OK writes
/// what changed as one step.
struct FieldPropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let store = FormsStore.shared
        if let original = store.propertiesOriginal, store.propertiesDraft != nil {
            let draft = Binding(get: { store.propertiesDraft ?? original }, set: { store.propertiesDraft = $0 })
            let locked = original.locked && draft.wrappedValue.locked
            DialogScaffold(symbol: Symbols.name(for: original.kind.icon), title: original.kind.propertiesTitle,
                           subtitle: String(localized: "Change this field’s name, look, position and behavior."),
                           width: store.propertiesTab == .actions || FieldPropertiesTab.tabs(for: original.kind).count > 6 ? 720 : 620) {
                VStack(alignment: .leading, spacing: 10) {
                    CapsuleSelector(items: FieldPropertiesTab.tabs(for: original.kind), selection: Binding(get: { store.propertiesTab }, set: { store.propertiesTab = $0 }), trackHeight: 30) {
                        Text($0.title)
                    }
                    Divider()
                    if locked {
                        Text("This field is locked. Unlock it to change its properties.").font(Typography.secondary).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        tabContent(draft, original: original)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                    }
                    .frame(minHeight: 300, maxHeight: 420)
                    .disabled(locked)
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            } footer: {
                Toggle("Locked", isOn: draft.locked).toggleStyle(.checkbox)
                DialogButtons(primaryTitle: String(localized: "OK"), cancel: { close() }, primary: { apply() })
            }
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
        }
    }

    @ViewBuilder
    private func tabContent(_ d: Binding<FormFieldDraft>, original: FormFieldDraft) -> some View {
        switch FormsStore.shared.propertiesTab {
        case .general: GeneralTab(d: d)
        case .appearance: AppearanceTab(d: d)
        case .position: PositionTab(d: d)
        case .options: OptionsTab(d: d)
        case .format: FormatTab(d: d)
        case .validate: ValidateTab(d: d)
        case .calculate: CalculateTab(d: d)
        case .actions: ActionsTab(d: d)
        }
    }

    private func close() {
        let store = FormsStore.shared
        store.propertiesDraft = nil
        store.propertiesOriginal = nil
        model.activeDialog = nil
        dismiss()
    }

    private func apply() {
        let store = FormsStore.shared
        guard let tab = model.activeTab, let original = store.propertiesOriginal, let edited = store.propertiesDraft else { return close() }
        do {
            let summary = try model.engine.formApplyFieldDraft(document: tab.id, original: original, edited: edited)
            tab.update(summary)
            model.refreshCommands()
            let state = store.state(tab)
            state.invalidate()
            // A renamed field stays selected.
            if edited.name.trimmingCharacters(in: .whitespaces) != original.name, let s = state.selected, s.name == original.field {
                state.selected = WidgetKey(name: edited.name.trimmingCharacters(in: .whitespaces), widget: s.widget)
            }
            close()
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Shared rows

/// A label column and a control column, as the dialog's grids.
struct PropertyRow<Content: View>: View {
    let label: LocalizedStringKey
    var width: CGFloat = 130
    @ViewBuilder var content: Content
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).frame(width: width, alignment: .trailing).foregroundStyle(.secondary)
            content
            Spacer(minLength: 0)
        }
    }
}

/// A check box for a `/Ff` bit (`inverted`: checked when the bit is clear).
struct FlagToggle: View {
    @Binding var flags: UInt32
    let bit: UInt32
    var inverted = false
    let label: LocalizedStringKey
    var body: some View {
        Toggle(label, isOn: Binding(
            get: { (flags & bit != 0) != inverted },
            set: { on in if on != inverted { flags |= bit } else { flags &= ~bit } }))
        .toggleStyle(.checkbox)
    }
}

/// Shared PDF `/Q` picker for text and choice Options.
struct AlignmentPicker: View {
    @Binding var quadding: Int64
    var body: some View {
        Picker("Alignment:", selection: Binding(get: { min(max(quadding, 0), 2) }, set: { quadding = $0 })) {
            Text("Left").tag(Int64(0))
            Text("Center").tag(Int64(1))
            Text("Right").tag(Int64(2))
        }
        .labelsHidden()
        .fixedSize()
    }
}

/// A number field with a unit, held to a range.
struct PointsField: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var suffix = " pt"
    var step = 0.5
    var body: some View {
        HStack(spacing: 4) {
            TextField("", value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }), format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.soft)
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
            Stepper("", value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }), in: range, step: step)
                .labelsHidden()
            if !suffix.isEmpty { Text(suffix.trimmingCharacters(in: .whitespaces)).foregroundStyle(.secondary) }
        }
    }
}

struct IntegerField: View {
    @Binding var value: UInt32
    let range: ClosedRange<UInt32>
    var body: some View {
        HStack(spacing: 4) {
            TextField("", value: Binding(get: { Int(value) }, set: { value = UInt32(min(max($0, Int(range.lowerBound)), Int(range.upperBound))) }), format: .number)
                .textFieldStyle(.soft)
                .multilineTextAlignment(.trailing)
                .frame(width: 70)
            Stepper("", value: Binding(get: { Int(value) }, set: { value = UInt32(min(max($0, Int(range.lowerBound)), Int(range.upperBound))) }), in: Int(range.lowerBound)...Int(range.upperBound))
                .labelsHidden()
        }
    }
}

extension FormBorderStyle {
    static let all: [FormBorderStyle] = [.solid, .dashed, .beveled, .inset, .underline]
    var title: String {
        switch self {
        case .solid: String(localized: "Solid")
        case .dashed: String(localized: "Dashed")
        case .beveled: String(localized: "Beveled")
        case .inset: String(localized: "Inset")
        case .underline: String(localized: "Underline")
        }
    }
}

extension FormFont {
    static let all: [FormFont] = [.helvetica, .times, .courier]
    var title: String {
        switch self {
        case .helvetica: "Helvetica"
        case .times: "Times Roman"
        case .courier: "Courier"
        }
    }
}

extension FormCheckStyle {
    static let all: [FormCheckStyle] = [.check, .circle, .cross, .diamond, .square, .star]
    var title: String {
        switch self {
        case .check: String(localized: "Check")
        case .circle: String(localized: "Circle")
        case .cross: String(localized: "Cross")
        case .diamond: String(localized: "Diamond")
        case .square: String(localized: "Square")
        case .star: String(localized: "Star")
        }
    }
}

// MARK: - Tabs

private struct GeneralTab: View {
    @Binding var d: FormFieldDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PropertyRow(label: "Name:") { TextField("Name", text: $d.name).textFieldStyle(.soft).frame(width: 340).labelsHidden() }
            PropertyRow(label: "Tooltip:") { TextField("Tooltip", text: $d.tooltip).textFieldStyle(.soft).frame(width: 340).labelsHidden() }
            SectionHeading(title: String(localized: "Common Properties"))
            Toggle("Read Only", isOn: $d.readOnly).toggleStyle(.checkbox)
            Toggle("Required", isOn: $d.required).toggleStyle(.checkbox)
        }
    }
}

private struct AppearanceTab: View {
    @Binding var d: FormFieldDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PropertyRow(label: "Font Size:") {
                Toggle("Auto", isOn: Binding(get: { d.fontSize == 0 }, set: { d.fontSize = $0 ? 0 : 12 })).toggleStyle(.checkbox)
                PointsField(value: $d.fontSize, range: 2...100, step: 0.25).disabled(d.fontSize == 0)
            }
            if let look = d.look {
                PropertyRow(label: "Font:") {
                    Picker("Font:", selection: Binding(get: { look.font }, set: { d.look?.font = $0 })) {
                        ForEach(FormFont.all, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                PropertyRow(label: "Text Color:") { FieldSwatches(current: look.text) { d.look?.text = $0 } }
                SectionHeading(title: String(localized: "Borders and Colors"))
                colourRow("Border Color:", look.border) { d.look?.border = $0 }
                colourRow("Fill Color:", look.fill) { d.look?.fill = $0 }
                PropertyRow(label: "Line Thickness:") {
                    Picker("Line Thickness:", selection: Binding(get: { look.width <= 1 ? 1.0 : (look.width <= 2 ? 2.0 : 3.0) }, set: { d.look?.width = $0 })) {
                        Text("Thin").tag(1.0)
                        Text("Medium").tag(2.0)
                        Text("Thick").tag(3.0)
                    }
                    .labelsHidden().fixedSize()
                }
                PropertyRow(label: "Line Style:") {
                    Picker("Line Style:", selection: Binding(get: { look.style }, set: { d.look?.style = $0 })) {
                        ForEach(FormBorderStyle.all, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private func colourRow(_ label: LocalizedStringKey, _ value: FormColor?, set: @escaping (FormColor?) -> Void) -> some View {
        PropertyRow(label: label) {
            Toggle("No color", isOn: Binding(get: { value == nil }, set: { set($0 ? nil : FormColor(red: 0, green: 0, blue: 0)) })).toggleStyle(.checkbox)
            FieldSwatches(current: value) { set($0) }
        }
    }
}

private struct PositionTab: View {
    @Binding var d: FormFieldDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Left:").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    PointsField(value: coordinate(0), range: -14_400...14_400)
                    Text("Bottom:").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    PointsField(value: coordinate(1), range: -14_400...14_400)
                }
                GridRow {
                    Text("Width:").foregroundStyle(.secondary)
                    PointsField(value: coordinate(2), range: 4...14_400)
                    Text("Height:").foregroundStyle(.secondary)
                    PointsField(value: coordinate(3), range: 4...14_400)
                }
            }
            Text("Points from the page’s bottom-left corner.").font(Typography.secondary).foregroundStyle(.secondary)
            PropertyRow(label: "Rotation:", width: 70) {
                Picker("Rotation:", selection: Binding(get: { d.rotation }, set: rotate)) {
                    ForEach([Int64(0), 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
    }

    private func coordinate(_ i: Int) -> Binding<Double> {
        Binding(get: { d.position.indices.contains(i) ? d.position[i] : 0 }, set: { if d.position.indices.contains(i) { d.position[i] = $0 } })
    }

    /// A quarter turn swaps width and height around the same centre.
    private func rotate(_ r: Int64) {
        let before = d.rotation
        d.rotation = r
        if (before % 180 == 0) != (r % 180 == 0), d.position.count == 4 {
            let (x, y, w, h) = (d.position[0], d.position[1], d.position[2], d.position[3])
            let (cx, cy) = (x + w / 2, y + h / 2)
            d.position = [cx - h / 2, cy - w / 2, h, w]
        }
    }
}

private struct OptionsTab: View {
    @Binding var d: FormFieldDraft
    @State private var newOption = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch d.kind {
            case .pushButton:
                PropertyRow(label: "Label", width: 60) { TextField("Label", text: $d.caption).textFieldStyle(.soft).frame(width: 340).labelsHidden() }
            case .text:
                textOptions
            case .checkBox, .radio:
                checkOptions
            default:
                choiceOptions
            }
        }
    }

    @ViewBuilder private var textOptions: some View {
        PropertyRow(label: "Alignment:", width: 110) { AlignmentPicker(quadding: $d.quadding) }
        PropertyRow(label: "Default Value:", width: 110) { TextField("Default Value", text: $d.defaultValue).textFieldStyle(.soft).frame(width: 260).labelsHidden() }
        Toggle("Multi-line", isOn: $d.multiline).toggleStyle(.checkbox).padding(.top, 6)
        FlagToggle(flags: $d.flags, bit: FieldFlag.doNotScroll, inverted: true, label: "Scroll long text")
        FlagToggle(flags: $d.flags, bit: FieldFlag.richText, label: "Allow Rich Text Formatting")
        HStack {
            Toggle("Limit of", isOn: $d.limit).toggleStyle(.checkbox)
            IntegerField(value: $d.maxLen, range: 0...10_000).disabled(!d.limit)
            Text("characters")
        }
        FlagToggle(flags: $d.flags, bit: FieldFlag.password, label: "Password")
        FlagToggle(flags: $d.flags, bit: FieldFlag.fileSelect, label: "Field is used for file selection")
        FlagToggle(flags: $d.flags, bit: FieldFlag.doNotSpellCheck, inverted: true, label: "Check spelling")
        HStack {
            FlagToggle(flags: Binding(get: { d.flags }, set: { new in
                d.flags = new
                if new & FieldFlag.comb != 0 {
                    // A comb needs a limit, one line and no password or file selection.
                    d.limit = true
                    d.multiline = false
                    d.flags &= ~(FieldFlag.password | FieldFlag.fileSelect)
                    if d.maxLen == 0 { d.maxLen = 10 }
                }
            }), bit: FieldFlag.comb, label: "Comb of")
            IntegerField(value: $d.maxLen, range: 1...500).disabled(d.flags & FieldFlag.comb == 0)
            Text("characters")
        }
    }

    @ViewBuilder private var checkOptions: some View {
        PropertyRow(label: "Export value", width: 90) { TextField("Export value", text: $d.exportValue).textFieldStyle(.soft).frame(width: 240).labelsHidden() }
        Toggle(d.kind == .checkBox ? "Check box is checked by default" : "Button is checked by default", isOn: Binding(
            get: { !d.defaultValue.isEmpty && d.defaultValue == d.onState },
            set: { d.defaultValue = $0 ? d.onState : "" }))
            .toggleStyle(.checkbox)
        if let style = d.checkStyle {
            PropertyRow(label: d.kind == .checkBox ? "Check Box Style:" : "Button Style:", width: 110) {
                Picker("Style", selection: Binding(get: { style }, set: { d.checkStyle = $0 })) {
                    ForEach(FormCheckStyle.all, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
        if d.kind == .radio {
            FlagToggle(flags: $d.flags, bit: FieldFlag.radiosInUnison, label: "Buttons with the same name and value are selected in unison")
        }
    }

    @ViewBuilder private var choiceOptions: some View {
        PropertyRow(label: "Alignment:", width: 70) { AlignmentPicker(quadding: $d.quadding) }
        PropertyRow(label: "Item:", width: 70) {
            TextField("Item", text: $newOption).textFieldStyle(.soft).frame(width: 240).labelsHidden().onSubmit(addOption)
            Button("Add", action: addOption).disabled(newOption.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        SectionHeading(title: String(localized: "Item List"))
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(d.options.enumerated()), id: \.offset) { i, option in
                    HStack {
                        Text(option).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if i > 0 { Button("Up") { d.options.swapAt(i - 1, i) }.controlSize(.small) }
                        Button("Delete") { d.options.remove(at: i) }.controlSize(.small).help("Delete \(option)")
                    }
                    .frame(minHeight: 24)
                }
            }
        }
        .frame(maxHeight: 140)
        if d.options.isEmpty {
            Text("Add the choices people pick from.").foregroundStyle(.secondary)
        }
        PropertyRow(label: "Default:", width: 70) {
            Picker("Default:", selection: $d.defaultValue) {
                Text("(none)").tag("")
                ForEach(d.options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
        FlagToggle(flags: $d.flags, bit: FieldFlag.sort, label: "Sort items")
        if d.kind == .combo {
            FlagToggle(flags: $d.flags, bit: FieldFlag.edit, label: "Allow user to enter custom text")
            FlagToggle(flags: $d.flags, bit: FieldFlag.doNotSpellCheck, inverted: true, label: "Check spelling")
        } else {
            FlagToggle(flags: $d.flags, bit: FieldFlag.multiSelect, label: "Multiple selection")
        }
        FlagToggle(flags: $d.flags, bit: FieldFlag.commitOnSelChange, label: "Commit selected value immediately")
    }

    private func addOption() {
        let t = newOption.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        d.options.append(t)
        newOption = ""
    }
}

private struct FormatTab: View {
    @Binding var d: FormFieldDraft

    enum Category: String, CaseIterable, Identifiable {
        case none, number, percent, date, time, special
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: String(localized: "None")
            case .number: String(localized: "Number")
            case .percent: String(localized: "Percentage")
            case .date: String(localized: "Date")
            case .time: String(localized: "Time")
            case .special: String(localized: "Special")
            }
        }
    }

    static let separators = ["1,234.56", "1234.56", "1.234,56", "1234,56", "1'234.56"]
    static let negatives = ["-1,234.01", "1,234.01 (red)", "(1,234.01)", "(1,234.01) (red)"]
    static let specials = ["Zip Code", "Zip Code + 4", "Phone Number", "Social Security Number", "Arbitrary Mask"]
    static let currencies = ["", "$", "€", "£", "¥", "CHF "]

    private var category: Category {
        switch d.format {
        case .none: .none
        case .number: .number
        case .percent: .percent
        case .date: .date
        case .time: .time
        case .special, .mask: .special
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PropertyRow(label: "Select format category:", width: 170) {
                Picker("Category", selection: Binding(get: { category }, set: pick)) {
                    ForEach(Category.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            details
            let example = formFormatExample(format: d.format)
            if !example.isEmpty {
                Text("Example: \(example)").foregroundStyle(.secondary).padding(.top, 4)
            }
        }
    }

    private func pick(_ c: Category) {
        guard c != category else { return }
        switch c {
        case .none: d.format = .none
        case .number: d.format = .number(decimals: 2, separator: 0, negative: 0, currency: "", prepend: true)
        case .percent: d.format = .percent(decimals: 2, separator: 0)
        case .date: d.format = .date(format: "mm/dd/yyyy")
        case .time: d.format = .time(format: "HH:MM")
        case .special: d.format = .special(kind: 0)
        }
    }

    @ViewBuilder private var details: some View {
        switch d.format {
        case .none:
            Text("The value is shown as typed.").foregroundStyle(.secondary)
        case .number(let decimals, let separator, let negative, let currency, let prepend):
            PropertyRow(label: "Decimal places:", width: 170) {
                IntegerField(value: Binding(get: { UInt32(decimals) }, set: { d.format = .number(decimals: UInt8($0), separator: separator, negative: negative, currency: currency, prepend: prepend) }), range: 0...10)
            }
            PropertyRow(label: "Separator style:", width: 170) {
                Picker("Separator style:", selection: Binding(get: { min(separator, 4) }, set: { d.format = .number(decimals: decimals, separator: $0, negative: negative, currency: currency, prepend: prepend) })) {
                    ForEach(0..<5, id: \.self) { i in Text(Self.separators[i]).tag(UInt8(i)) }
                }
                .labelsHidden().fixedSize()
            }
            PropertyRow(label: "Currency symbol:", width: 170) {
                Picker("Currency symbol:", selection: Binding(get: { currency }, set: { d.format = .number(decimals: decimals, separator: separator, negative: negative, currency: $0, prepend: prepend) })) {
                    ForEach(Self.currencies, id: \.self) { c in Text(c.isEmpty ? String(localized: "None") : c).tag(c) }
                }
                .labelsHidden().fixedSize()
                Toggle("Before the number", isOn: Binding(get: { prepend }, set: { d.format = .number(decimals: decimals, separator: separator, negative: negative, currency: currency, prepend: $0) })).toggleStyle(.checkbox)
            }
            PropertyRow(label: "Negative number style:", width: 170) {
                Picker("Negative number style:", selection: Binding(get: { min(negative, 3) }, set: { d.format = .number(decimals: decimals, separator: separator, negative: $0, currency: currency, prepend: prepend) })) {
                    ForEach(0..<4, id: \.self) { i in Text(Self.negatives[i]).tag(UInt8(i)) }
                }
                .labelsHidden().fixedSize()
            }
        case .percent(let decimals, let separator):
            PropertyRow(label: "Decimal places:", width: 170) {
                IntegerField(value: Binding(get: { UInt32(decimals) }, set: { d.format = .percent(decimals: UInt8($0), separator: separator) }), range: 0...10)
            }
            PropertyRow(label: "Separator style:", width: 170) {
                Picker("Separator style:", selection: Binding(get: { min(separator, 4) }, set: { d.format = .percent(decimals: decimals, separator: $0) })) {
                    ForEach(0..<5, id: \.self) { i in Text(Self.separators[i]).tag(UInt8(i)) }
                }
                .labelsHidden().fixedSize()
            }
        case .date(let format):
            datePresets(format, presets: formDatePresets()) { d.format = .date(format: $0) }
        case .time(let format):
            datePresets(format, presets: formTimePresets()) { d.format = .time(format: $0) }
        case .special(let kind):
            specialPicker(Int(min(kind, 4)))
        case .mask(let mask):
            specialPicker(4)
            PropertyRow(label: "Mask:", width: 170) {
                TextField("Mask", text: Binding(get: { mask }, set: { d.format = .mask(mask: $0) })).textFieldStyle(.soft).frame(width: 160).labelsHidden()
            }
            Text("9 digit, A letter, O letter or digit, X any character").font(Typography.secondary).foregroundStyle(.secondary)
        }
    }

    private func datePresets(_ format: String, presets: [String], set: @escaping (String) -> Void) -> some View {
        PropertyRow(label: "Format:", width: 70) {
            Picker("Format:", selection: Binding(get: { format }, set: set)) {
                if !presets.contains(format) { Text(format).tag(format) }
                ForEach(presets, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().frame(width: 170)
            Text("Custom:").foregroundStyle(.secondary)
            TextField("Custom", text: Binding(get: { format }, set: set)).textFieldStyle(.soft).frame(width: 120).labelsHidden()
        }
    }

    private func specialPicker(_ index: Int) -> some View {
        Picker("Special", selection: Binding(get: { index }, set: { i in d.format = i == 4 ? .mask(mask: "999-999") : .special(kind: UInt8(i)) })) {
            ForEach(0..<5, id: \.self) { i in Text(LocalizedStringKey(Self.specials[i])).tag(i) }
        }
        .labelsHidden().fixedSize()
    }
}

private struct ValidateTab: View {
    @Binding var d: FormFieldDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Validate", selection: Binding(get: { if case .range = d.validate { true } else { false } }, set: { ranged in
                if !ranged { d.validate = .none } else if case .none = d.validate { d.validate = .range(min: 0, max: 100) }
            })) {
                Text("Field value is not validated").tag(false)
                Text("Field value is in range:").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if case .range(let min, let max) = d.validate {
                HStack(spacing: 10) {
                    Toggle("From:", isOn: Binding(get: { min != nil }, set: { d.validate = .range(min: $0 ? (min ?? 0) : nil, max: max) })).toggleStyle(.checkbox)
                    PointsField(value: Binding(get: { min ?? 0 }, set: { d.validate = .range(min: $0, max: max) }), range: -1e12...1e12, suffix: "", step: 1).disabled(min == nil)
                    Toggle("To:", isOn: Binding(get: { max != nil }, set: { d.validate = .range(min: min, max: $0 ? (max ?? 100) : nil) })).toggleStyle(.checkbox)
                    PointsField(value: Binding(get: { max ?? 100 }, set: { d.validate = .range(min: min, max: $0) }), range: -1e12...1e12, suffix: "", step: 1).disabled(max == nil)
                }
                .padding(.leading, 20)
            }
        }
    }
}

private struct CalculateTab: View {
    @Binding var d: FormFieldDraft

    enum Mode: Hashable { case none, simple, notation }

    static let ops: [(FormCalcOp, String)] = [(.sum, "sum (+)"), (.product, "product (x)"), (.average, "average"), (.minimum, "minimum"), (.maximum, "maximum")]

    private var mode: Mode {
        switch d.calculate {
        case .none: .none
        case .simple: .simple
        case .notation: .notation
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Calculate", selection: Binding(get: { mode }, set: set)) {
                Text("Value is not calculated").tag(Mode.none)
                Text("Value is the").tag(Mode.simple)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if case .simple(let op, let fields) = d.calculate {
                HStack {
                    Picker("Operation", selection: Binding(get: { op }, set: { d.calculate = .simple(op: $0, fields: fields) })) {
                        ForEach(Self.ops, id: \.0) { Text(LocalizedStringKey($0.1)).tag($0.0) }
                    }
                    .labelsHidden().fixedSize()
                    Text("of the following fields:")
                }
                .padding(.leading, 24)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(d.others, id: \.self) { name in
                            Toggle(name, isOn: Binding(get: { fields.contains(name) }, set: { on in
                                var f = fields
                                if on { f.append(name) } else { f.removeAll { $0 == name } }
                                d.calculate = .simple(op: op, fields: f)
                            }))
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
                .padding(.leading, 24)
            }
            Picker("Notation", selection: Binding(get: { mode == .notation ? Mode.notation : Mode.none }, set: { if $0 == .notation { set(.notation) } })) {
                Text("Simplified field notation:").tag(Mode.notation)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if case .notation(let expression) = d.calculate {
                TextField("Price * Quantity", text: Binding(get: { expression }, set: { d.calculate = .notation(expression: $0) }), axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.soft)
                    .frame(width: 420)
                Text("Field names with + - * / and parentheses; put \\ before spaces in names.").font(Typography.secondary).foregroundStyle(.secondary)
            }
        }
    }

    private func set(_ m: Mode) {
        guard m != mode else { return }
        switch m {
        case .none: d.calculate = .none
        case .simple: d.calculate = .simple(op: .sum, fields: [])
        case .notation: d.calculate = .notation(expression: "")
        }
    }
}

extension FormTrigger {
    static let all: [FormTrigger] = [.mouseUp, .mouseDown, .mouseEnter, .mouseExit, .onFocus, .onBlur]
    var title: String {
        switch self {
        case .mouseUp: String(localized: "Mouse Up")
        case .mouseDown: String(localized: "Mouse Down")
        case .mouseEnter: String(localized: "Mouse Enter")
        case .mouseExit: String(localized: "Mouse Exit")
        case .onFocus: String(localized: "On Focus")
        case .onBlur: String(localized: "On Blur")
        }
    }
}

private struct ActionsTab: View {
    @Binding var d: FormFieldDraft
    @State private var trigger: FormTrigger = .mouseUp
    @State private var kind = 0
    @State private var text = ""
    @State private var editing: FormTrigger?
    @State private var error: String?

    static let kinds = ["Run a JavaScript", "Open a web link", "Reset a form", "Execute a menu item", "Go to a page view", "Show a field", "Hide a field", "Submit a form"]

    private var hint: String {
        switch kind {
        case 0: "JavaScript"
        case 1: "https://…"
        case 2: String(localized: "Fields to reset (comma-separated; empty: all)")
        case 3: String(localized: "Print, NextPage, PrevPage, FirstPage or LastPage")
        case 4: String(localized: "Page number")
        case 5, 6: String(localized: "Field names (comma-separated)")
        default: String(localized: "URL to submit to")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(editing != nil ? "Edit Action" : "Add an Action").font(Typography.bodyEmphasis)
            PropertyRow(label: "Select Trigger:", width: 110) {
                Picker("Select Trigger:", selection: $trigger) { ForEach(FormTrigger.all, id: \.self) { Text($0.title).tag($0) } }
                    .labelsHidden().fixedSize().frame(width: 220, alignment: .leading).disabled(editing != nil)
            }
            PropertyRow(label: "Select Action:", width: 110) {
                Picker("Select Action:", selection: $kind) { ForEach(0..<Self.kinds.count, id: \.self) { Text(LocalizedStringKey(Self.kinds[$0])).tag($0) } }
                    .labelsHidden().fixedSize().frame(width: 220, alignment: .leading).disabled(editing != nil)
            }
            PropertyRow(label: kind == 0 ? "Script:" : "Value:", width: 110) {
                if kind == 0 {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 340, height: 60)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
                        .overlay(alignment: .topLeading) { if text.isEmpty { Text(hint).foregroundStyle(.tertiary).padding(6).allowsHitTesting(false) } }
                } else {
                    TextField(hint, text: $text).textFieldStyle(.soft).frame(width: 340)
                }
            }
            HStack {
                Button(editing != nil ? "Update" : "Add", action: commit)
                if editing != nil { Button("Discard") { reset() } }
            }
            if let error { Text(LocalizedStringKey(error)).font(Typography.secondary).foregroundStyle(.secondary) }
            Text("Actions").font(Typography.bodyEmphasis).padding(.top, 6)
            VStack(alignment: .leading, spacing: 4) {
                if d.actions.isEmpty { Text("No actions").foregroundStyle(.secondary) }
                ForEach(Array(d.actions.enumerated()), id: \.offset) { i, entry in
                    HStack {
                        Text(entry.trigger.title).fontWeight(.semibold)
                        let more = d.chained.first { $0.trigger == entry.trigger }?.more ?? 0
                        Text(more == 0 ? entry.description : "\(entry.description), \(more == 1 ? String(localized: "then 1 more action") : String(localized: "then \(more) more actions"))")
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if case .javaScript(let script) = entry.action {
                            Button("Edit") { editing = entry.trigger; trigger = entry.trigger; kind = 0; text = script }
                                .controlSize(.small).disabled(editing != nil)
                        }
                        Button("Delete") {
                            if editing == entry.trigger { reset() }
                            d.actions.remove(at: i)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func commit() {
        do {
            let action = try formActionFromChoice(kind: UInt32(kind), text: text)
            d.actions.removeAll { $0.trigger == trigger }
            d.actions.append(FormActionEntry(trigger: trigger, action: action, description: formActionDescribe(action: action)))
            d.actions.sort { (FormTrigger.all.firstIndex(of: $0.trigger) ?? 0) < (FormTrigger.all.firstIndex(of: $1.trigger) ?? 0) }
            text = ""
            editing = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func reset() {
        trigger = .mouseUp
        kind = 0
        text = ""
        editing = nil
    }
}
