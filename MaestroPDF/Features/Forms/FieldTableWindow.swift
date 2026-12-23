import AppKit
import SwiftUI

/// The Text Field Table window (upstream `tools/field_table_ui.rs`): a non-modal 440-point panel
/// that turns the area drawn with the table tool into rows and columns of text fields. It closes
/// when the document changes, on Escape, or when the form is no longer being prepared.
@MainActor
enum FieldTableWindow {
    private static var panel: NSPanel?

    static func open(model: AppModel, tab: DocumentTab, page: Int, rect: FormViewRect, click: Bool) {
        do {
            let draft = try model.engine.formTableNew(document: tab.id, page: UInt32(page), rect: rect, click: click)
            FormsStore.shared.tableSetup = FieldTableSetup(document: tab.id, revision: tab.revision, draft: draft)
        } catch {
            model.errorMessage = error.localizedDescription
            return
        }
        // The window lasts while the form is prepared: the panel opens to keep it prepared.
        model.leftPanel = .tool("form")
        model.leftOpen = true
        close()
        let host = NSHostingView(rootView: FieldTableView().environment(model))
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = String(localized: "Text Field Table")
        p.contentView = host
        p.isFloatingPanel = true
        p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = false
        if let main = NSApp.keyWindow ?? NSApp.mainWindow {
            let f = main.frame
            p.setFrameTopLeftPoint(NSPoint(x: f.minX + 120, y: f.maxY - 100))
        } else {
            p.center()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { _ in
            MainActor.assumeIsolated {
                FormsStore.shared.tableSetup = nil
                panel = nil
            }
        }
        panel = p
        p.makeKeyAndOrderFront(nil)
    }

    static func close() {
        FormsStore.shared.tableSetup = nil
        panel?.close()
        panel = nil
    }

    static var isOpen: Bool { panel != nil }
}

/// The window's controls (upstream `field_table_ui::body`).
struct FieldTableView: View {
    @Environment(AppModel.self) private var model
    @State private var layout: FormTableLayout?

    var body: some View {
        let store = FormsStore.shared
        if let setup = store.tableSetup {
            let d = Binding(get: { store.tableSetup?.draft ?? setup.draft }, set: { store.tableSetup?.draft = $0 })
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text("Rows").gridColumnAlignment(.leading).frame(minWidth: 120, alignment: .leading)
                        IntegerField(value: d.rows, range: 1...100)
                    }
                    GridRow {
                        Text("Columns")
                        IntegerField(value: Binding(get: { UInt32(d.wrappedValue.columns.count) }, set: { d.wrappedValue = formTableSetColumns(draft: d.wrappedValue, columns: $0) }), range: 1...50)
                    }
                    GridRow {
                        Text("Row spacing")
                        PointsField(value: d.rowGap, range: 0...100, step: 1)
                    }
                    GridRow {
                        Text("Column spacing")
                        PointsField(value: d.columnGap, range: 0...100, step: 1).disabled(d.wrappedValue.columns.count < 2)
                    }
                    GridRow {
                        Text("First row number")
                        IntegerField(value: d.firstRow, range: 0...99_999)
                    }
                }
                Divider().padding(.vertical, 4)
                HStack {
                    Text("Column widths").font(Typography.bodyEmphasis)
                    Spacer()
                    Button("Distribute evenly") {
                        for i in d.wrappedValue.columns.indices { d.wrappedValue.columns[i].width = 1 }
                    }
                    .controlSize(.small)
                    .disabled(d.wrappedValue.columns.count < 2)
                }
                ColumnBar(draft: d)
                Text("Field names").font(Typography.bodyEmphasis).padding(.top, 4)
                Text("N or {row} is the row number, {col} the column number, {seq} the cell number. With none of them, the row number goes last.")
                    .font(Typography.secondary).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                columnFields(d)
                summary
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { FieldTableWindow.close() }.keyboardShortcut(.cancelAction)
                    Button("Add fields") { add(d.wrappedValue) }
                        .buttonStyle(.pillPrimary)
                        .keyboardShortcut(.defaultAction)
                        .disabled(layout?.editError != nil || layout?.cellsError != nil)
                }
                .padding(.top, 8)
            }
            .padding(16)
            .frame(width: 440)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { relayout() }
            .onChange(of: store.tableSetup?.draft) { _, _ in relayout() }
            .appStyle()
            .onChange(of: model.activeTab?.revision) { _, _ in if !belongs { FieldTableWindow.close() } }
            .onChange(of: model.activeTabID) { _, _ in if !belongs { FieldTableWindow.close() } }
            .onChange(of: FormsStore.shared.isPreparing(model)) { _, preparing in if !preparing { FieldTableWindow.close() } }
        } else {
            Color.clear.frame(width: 440, height: 10)
        }
    }

    /// The window belongs to one page of one document while it is being prepared, at the edit it
    /// was opened at.
    private var belongs: Bool {
        guard let s = FormsStore.shared.tableSetup, let tab = model.activeTab else { return false }
        return tab.id == s.document && tab.revision == s.revision
    }

    @ViewBuilder private func columnFields(_ d: Binding<FormTableDraft>) -> some View {
        let shares = shares(d.wrappedValue)
        let fields = VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(d.wrappedValue.columns.enumerated()), id: \.offset) { c, _ in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Column \(c + 1)").font(Typography.bodyEmphasis)
                        Spacer()
                        Text(sizeLabel(c, share: shares[c])).font(Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
                    }
                    TextField("Column \(c + 1)", text: Binding(get: { d.wrappedValue.columns.indices.contains(c) ? d.wrappedValue.columns[c].pattern : "" }, set: { if d.wrappedValue.columns.indices.contains(c) { d.wrappedValue.columns[c].pattern = $0 } }))
                        .textFieldStyle(.soft)
                        .labelsHidden()
                }
            }
        }
        if d.wrappedValue.columns.count > 3 {
            ScrollView { fields }.frame(maxHeight: 180)
        } else {
            fields
        }
    }

    private func sizeLabel(_ column: Int, share: Double) -> String {
        guard let cells = layout?.cells, layout?.cellsError == nil, cells.indices.contains(column) else { return "—" }
        let width = Double(cells[column].rect.width).formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(width) pt · \(share.formatted(.percent.precision(.fractionLength(0))))")
    }

    @ViewBuilder private var summary: some View {
        if let layout {
            if layout.cellsError == nil {
                let names = layout.cells.map(\.name)
                let shown: String = switch names.count {
                case 0: ""
                case 1: names[0]
                case 2: "\(names[0]), \(names[1])"
                default: "\(names[0]), \(names[1]) … \(names[names.count - 1])"
                }
                HStack {
                    Text(names.count == 1 ? String(localized: "1 field") : String(localized: "\(names.count) fields")).foregroundStyle(.secondary)
                    Text(shown).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle).help(shown)
                }
                .padding(.top, 4)
            }
            if let error = layout.editError ?? layout.cellsError {
                Text(error).font(Typography.secondary).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func shares(_ d: FormTableDraft) -> [Double] {
        let total = d.columns.reduce(0) { $0 + $1.width }
        let n = Double(max(d.columns.count, 1))
        return d.columns.map { total > 0 && total.isFinite ? $0.width / total : 1 / n }
    }

    private func relayout() {
        guard let s = FormsStore.shared.tableSetup else { return }
        layout = try? model.engine.formTableLayout(document: s.document, draft: s.draft)
    }

    private func add(_ draft: FormTableDraft) {
        guard let tab = model.activeTab else { return }
        do {
            let summary = try model.engine.formTableAdd(document: tab.id, draft: draft)
            tab.update(summary)
            model.refreshCommands()
            FormsStore.shared.state(tab).invalidate()
            FieldTableWindow.close()
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

/// The columns as a bar with a divider between each two, dragged to share the width differently
/// (upstream `column_bar`, `move_divider`).
private struct ColumnBar: View {
    @Binding var draft: FormTableDraft
    private let minShare = 0.05

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 100)
            let total = draft.columns.reduce(0) { $0 + $1.width }
            let shares = draft.columns.map { total > 0 ? $0.width / total : 1 / Double(max(draft.columns.count, 1)) }
            let edges = shares.indices.map { i in shares.prefix(i + 1).reduce(0, +) }
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.track)
                ForEach(Array(shares.enumerated()), id: \.offset) { i, share in
                    let x0 = i == 0 ? 0 : edges[i - 1]
                    Text(share.formatted(.percent.precision(.fractionLength(0)))).font(Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: max(CGFloat(share) * width, 1))
                        .offset(x: CGFloat(x0) * width)
                }
                ForEach(0..<max(draft.columns.count - 1, 0), id: \.self) { i in
                    Capsule().fill(Palette.accent)
                        .frame(width: 4, height: 22)
                        .contentShape(Rectangle().inset(by: -4))
                        .offset(x: CGFloat(edges[i]) * width - 2)
                        .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                            let at = Double(min(max(value.location.x, 0), width) / width)
                            move(i, to: at)
                        })
                        .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                        .help("Drag to resize the columns")
                        .accessibilityLabel(Text("Divider \(i + 1)"))
                        .accessibilityAdjustableAction { direction in
                            move(i, to: edges[i] + (direction == .increment ? 0.01 : -0.01))
                        }
                }
            }
        }
        .frame(height: 28)
    }

    /// Move the divider after column `i` to `at` (a share of the whole width); the two columns it
    /// divides keep at least 5 % each, or a quarter of what they share when that is less.
    private func move(_ i: Int, to at: Double) {
        let total = draft.columns.reduce(0) { $0 + $1.width }
        guard draft.columns.indices.contains(i + 1), total > 0, total.isFinite else { return }
        let before = draft.columns.prefix(i).reduce(0) { $0 + $1.width } / total
        let (a, b) = (draft.columns[i].width, draft.columns[i + 1].width)
        let pair = (a + b) / total
        let least = min(minShare, pair / 4)
        let left = min(max(at - before, least), pair - least)
        draft.columns[i].width = left * total
        draft.columns[i + 1].width = (pair - left) * total
    }
}
