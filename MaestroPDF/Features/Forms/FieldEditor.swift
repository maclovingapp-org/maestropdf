import AppKit
import SwiftUI

/// The in-place editor of the field being filled in: a text box over a text, date or editable
/// combo field, a combo box's list, and a date field's calendar (upstream `forms_ui::overlay`).
struct FieldEditor: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let field: FormFieldInfo
    let widget: FormWidgetInfo
    let rect: CGRect
    let zoom: CGFloat

    var body: some View {
        let typed = field.kind == .text || (field.kind == .combo && field.editableCombo)
        ZStack(alignment: .topLeading) {
            if typed, field.fillable {
                InPlaceTextField(
                    text: Binding(get: { state.focus?.text ?? "" }, set: { new in
                        var value = new
                        if let limit = field.maxLen, limit > 0, value.count > Int(limit) { value = String(value.prefix(Int(limit))) }
                        state.focus?.text = value
                    }),
                    selectAll: state.focus?.selectAll ?? false,
                    secure: field.password,
                    multiline: field.multiline,
                    alignment: field.quadding == 1 ? .center : (field.quadding == 2 ? .right : .left),
                    fontSize: fontSize,
                    fit: fit,
                    onCommit: { if isFocused { FormActions.commitTyping(model, tab) } },
                    onCancel: { if isFocused { state.focus = nil } },
                    onTab: { forward in if isFocused { FormActions.tabToNext(model, tab, forward: forward) } }
                )
                .id("\(field.name)#\(widget.index)")
                .frame(width: max(rect.width, 8), height: max(rect.height, 8))
                .accessibilityLabel(Text(field.tooltip ?? field.name))
            } else {
                Color.clear.frame(width: max(rect.width, 2), height: max(rect.height, 2))
            }
        }
        .popover(isPresented: popupBinding, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            if field.kind == .combo {
                ComboOptionList(field: field) { export in
                    state.focus = nil
                    FormActions.edit(model, tab) { try model.engine.formSetValue(document: tab.id, name: field.name, value: .choice(values: [export])) }
                }
            } else if let format = field.dateFormat {
                DateCalendar(text: state.focus?.text ?? "", format: format) { picked in
                    state.focus?.text = picked
                    FormActions.commitTyping(model, tab)
                }
            }
        }
        .offset(x: rect.minX, y: rect.minY)
    }

    /// This editor's field is still the one in focus (an editor closing after Tab moved on must
    /// not commit the next field).
    private var isFocused: Bool { state.focus?.name == field.name && state.focus?.widget == Int(widget.index) }

    private var popupBinding: Binding<Bool> {
        Binding(
            get: { (state.focus?.popupOpen ?? false) && (field.kind == .combo || field.dateFormat != nil) },
            set: { open in
                state.focus?.popupOpen = open
                if !open, field.kind == .combo, !field.editableCombo { state.focus = nil }
            })
    }

    /// The field's `/DA` size, or for auto size the engine's fit of what is typed (a comb's cells
    /// by their height), on screen.
    private var fontSize: CGFloat {
        FormTextSizing.screenFont(field, widget, text: state.focus?.text ?? "", zoom: zoom)
    }

    /// A text field that doesn't scroll takes only what fits (upstream `settle_text_editor`).
    private var fit: (@MainActor (String, String) -> (String, Int)?)? {
        guard field.kind == .text, field.flags & FieldFlag.doNotScroll != 0 else { return nil }
        let engine = model.engine, document = tab.id, name = field.name, index = widget.index
        return { before, after in
            guard let fitted = try? engine.formFitTyping(document: document, name: name, widget: index, before: before, after: after) else { return nil }
            return (fitted.text, Int(fitted.caret))
        }
    }
}

/// A combo box's options (at most 260 points tall).
struct ComboOptionList: View {
    let field: FormFieldInfo
    let pick: @MainActor (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(field.options.enumerated()), id: \.offset) { _, option in
                    Button { pick(option.export) } label: {
                        HStack {
                            Text(option.display).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            if field.value.contains(option.export) { Image(icon: "checkmark").foregroundStyle(Palette.accent) }
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: Metrics.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ComboRowStyle())
                    .help(option.display)
                }
                if field.options.isEmpty {
                    Text("No choices").foregroundStyle(.secondary).padding(8)
                }
            }
            .padding(4)
        }
        .frame(minWidth: 160, maxHeight: 260)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ComboRowStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                .fill(configuration.isPressed || hovered ? Palette.hover : .clear))
            .onHover { hovered = $0 }
    }
}

/// The date picker under a focused date field: a month of days and a Today button
/// (upstream `forms_ui::calendar`).
struct DateCalendar: View {
    let text: String
    let format: String
    let pick: @MainActor (String) -> Void
    @State private var shown: (year: Int, month: Int)?
    @State private var seenText: String?

    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let weekdays = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]

    var body: some View {
        let current = formParseDate(text: text, format: format)
        let today = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let (y, m) = month(current: current, today: today)
        VStack(spacing: 6) {
            HStack {
                IconButton("chevron.left", help: "Previous month", size: 22, symbolSize: 11) { step(-1, from: (y, m)) }
                Spacer()
                Text(verbatim: "\(String(localized: String.LocalizationValue(Self.months[m - 1]))) \(y)").font(Typography.bodyEmphasis)
                Spacer()
                IconButton("chevron.right", help: "Next month", size: 22, symbolSize: 11) { step(1, from: (y, m)) }
            }
            Grid(horizontalSpacing: 4, verticalSpacing: 2) {
                GridRow {
                    ForEach(Self.weekdays, id: \.self) { d in Text(LocalizedStringKey(d)).font(Typography.secondary).foregroundStyle(.secondary).frame(width: 26) }
                }
                ForEach(weeks(y, m), id: \.self) { week in
                    GridRow {
                        ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                            if let day {
                                let selected = current.map { Int($0.year) == y && Int($0.month) == m && Int($0.day) == day } ?? false
                                let isToday = today.year == y && today.month == m && today.day == day
                                Button { pick(formFormatDate(date: FormDate(year: Int32(y), month: UInt32(m), day: UInt32(day)), format: format)) } label: {
                                    Text("\(day)")
                                        .font(isToday ? Typography.bodyEmphasis : Typography.body)
                                        .monospacedDigit()
                                        .frame(width: 26, height: 22)
                                        .background(selected ? Palette.selectionFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("\(Self.months[m - 1]) \(day), \(String(y))")
                            } else {
                                Color.clear.frame(width: 26, height: 22)
                            }
                        }
                    }
                }
            }
            if let ty = today.year, let tm = today.month, let td = today.day {
                Button("Today") { pick(formFormatDate(date: FormDate(year: Int32(ty), month: UInt32(tm), day: UInt32(td)), format: format)) }
                    .controlSize(.small)
                    .help("\(Self.months[tm - 1]) \(td), \(String(ty))")
            }
        }
        .padding(10)
        .onChange(of: text) { _, new in if seenText != new { seenText = new; if let d = formParseDate(text: new, format: format) { shown = (Int(d.year), Int(d.month)) } } }
    }

    private func month(current: FormDate?, today: DateComponents) -> (Int, Int) {
        if let shown { return (shown.year, min(max(shown.month, 1), 12)) }
        if let c = current { return (Int(c.year), min(max(Int(c.month), 1), 12)) }
        return (today.year ?? 2026, today.month ?? 1)
    }

    private func step(_ by: Int, from: (Int, Int)) {
        var (y, m) = from
        m += by
        if m < 1 { m = 12; y -= 1 }
        if m > 12 { m = 1; y += 1 }
        shown = (y, m)
    }

    /// The month's days by week, Sunday first; `nil` pads the first and last weeks.
    private func weeks(_ y: Int, _ m: Int) -> [[Int?]] {
        let calendar = Calendar(identifier: .gregorian)
        guard let first = calendar.date(from: DateComponents(year: y, month: m, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: first) else { return [] }
        let lead = calendar.component(.weekday, from: first) - 1
        var cells: [Int?] = Array(repeating: nil, count: lead) + range.map { Optional($0) }
        while cells.count % 7 != 0 { cells.append(nil) }
        return stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<$0 + 7]) }
    }
}

/// An AppKit text field over a form field: black text on the editor's pale fill, the field's own
/// alignment and size; Enter commits, Escape cancels, Tab and Shift+Tab move on, clicking away
/// commits.
struct InPlaceTextField: NSViewRepresentable {
    @Binding var text: String
    let selectAll: Bool
    let secure: Bool
    let multiline: Bool
    let alignment: NSTextAlignment
    let fontSize: CGFloat
    /// For a field that doesn't scroll: the edit from the first text to the second as the field
    /// takes it, and where the caret goes (in characters).
    var fit: (@MainActor (String, String) -> (String, Int)?)?
    let onCommit: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    let onTab: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field: NSTextField = secure ? NSSecureTextField() : NSTextField()
        field.isBordered = false
        field.drawsBackground = true
        field.backgroundColor = NSColor(red: 1, green: 1, blue: 0xF4 / 255.0, alpha: 1)
        field.textColor = .black
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.usesSingleLineMode = !multiline
        field.cell?.wraps = multiline
        field.cell?.isScrollable = !multiline
        field.lineBreakMode = multiline ? .byWordWrapping : .byClipping
        configure(field)
        field.stringValue = text
        DispatchQueue.main.async {
            guard let window = field.window else { return }
            window.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                if selectAll { editor.selectAll(nil) } else { editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0) }
            }
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        configure(field)
        if field.stringValue != text { field.stringValue = text }
    }

    private func configure(_ field: NSTextField) {
        field.font = .systemFont(ofSize: fontSize)
        field.alignment = alignment
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InPlaceTextField
        init(_ parent: InPlaceTextField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            let after = field.stringValue
            if let fit = parent.fit, let (kept, caret) = fit(parent.text, after), kept != after {
                field.stringValue = kept
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: (String(kept.prefix(max(caret, 0))) as NSString).length, length: 0)
                }
                parent.text = kept
                return
            }
            parent.text = after
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)) where !parent.multiline:
                parent.onCommit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(true)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(false)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            default:
                return false
            }
        }

        func controlTextDidEndEditing(_ note: Notification) {
            parent.onCommit()
        }
    }
}
