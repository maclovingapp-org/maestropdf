import SwiftUI

/// Document Properties tabs (upstream `PropsTab`), in its order.
enum PropertiesTab: String, CaseIterable, Identifiable {
    case description, initialView, security, fonts, custom, advanced, spaceAudit
    var id: String { rawValue }

    var title: String {
        switch self {
        case .description: String(localized: "Description")
        case .initialView: String(localized: "Initial View")
        case .security: String(localized: "Security")
        case .fonts: String(localized: "Fonts")
        case .custom: String(localized: "Custom")
        case .advanced: String(localized: "Advanced")
        case .spaceAudit: String(localized: "Space Audit")
        }
    }

    /// The tab the next opening shows (`protect.properties` opens Security, reading options Advanced).
    @MainActor static var requested: PropertiesTab = .description
}

/// Document Properties (upstream `dialog_properties`, dialogs.rs:472-900): seven tabs over a
/// draft of the editable values; OK writes the changes as one undo step.
struct PropertiesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var tab: PropertiesTab = PropertiesTab.requested
    @State private var props: DocumentProperties?
    @State private var draft: PropertiesDraft?
    @State private var audit: [SpaceUseRow]?
    @State private var changes: UInt32 = 0
    @State private var customName = ""
    @State private var customValue = ""
    @State private var showRepairLog = false

    var body: some View {
        DialogScaffold(symbol: "doc.text.magnifyingglass", title: String(localized: "Document properties"),
                       subtitle: String(localized: "The document’s details, opening view, security and fonts."), width: 700) {
            VStack(alignment: .leading, spacing: 0) {
                CapsuleSelector(items: PropertiesTab.allCases, selection: $tab, trackHeight: 30) { Text($0.title) }
                    .padding(.horizontal, DialogMetrics.inset)
                    .padding(.bottom, 12)
                Divider()
                ScrollView {
                    if let props, let draft = Binding($draft) {
                        content(props, draft)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding(.horizontal, DialogMetrics.inset)
                            .padding(.top, 12)
                            .padding(.bottom, 16)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .frame(height: 440)
            }
        } footer: {
            footer
        }
        .onAppear(perform: load)
        .onChange(of: tab) { _, new in if new == .spaceAudit { loadAudit() } }
        .onChange(of: draftKey) { _, _ in countChanges() }
    }

    private var draftKey: String {
        guard let d = draft else { return "" }
        return "\(d.title)|\(d.author)|\(d.subject)|\(d.keywords)|\(d.initialView)|\(d.custom)"
    }

    private func load() {
        PropertiesTab.requested = .description
        guard let t = model.activeTab, let p = try? model.engine.documentProperties(document: t.id) else { return }
        props = p
        draft = PropertiesDraft(title: p.title, author: p.author, subject: p.subject, keywords: p.keywords, initialView: p.initialView, custom: p.custom)
        if tab == .spaceAudit { loadAudit() }
    }

    private func loadAudit() {
        guard audit == nil, let t = model.activeTab else { return }
        let engine = model.engine
        let id = t.id
        Task {
            let rows = await Task.detached { (try? engine.dialogsSpaceAudit(document: id)) ?? [] }.value
            audit = rows
        }
    }

    private func countChanges() {
        guard let t = model.activeTab, let draft else { changes = 0; return }
        changes = (try? model.engine.propertiesChangeCount(document: t.id, draft: draft)) ?? 0
    }

    // MARK: Footer (upstream dialog_footer: OK / Cancel when the draft changed, else Close)

    private var footer: some View {
        DialogButtons(showsCancel: changes > 0,
                      primaryTitle: changes > 0 ? String(localized: "OK") : String(localized: "Close"),
                      cancel: { dismiss() },
                      primary: { if changes > 0 { apply() } else { dismiss() } })
    }

    private func apply() {
        guard let t = model.activeTab, let draft else { return }
        model.applyEdit(t) { try model.engine.applyDocumentProperties(document: t.id, draft: draft) }
        dismiss()
    }

    // MARK: Tabs

    @ViewBuilder
    private func content(_ p: DocumentProperties, _ d: Binding<PropertiesDraft>) -> some View {
        switch tab {
        case .description: description(p, d)
        case .initialView: initialView(p, d)
        case .security: security(p)
        case .fonts: fonts(p)
        case .custom: custom(p, d)
        case .advanced: advanced(p, d)
        case .spaceAudit: spaceAudit
        }
    }

    private func description(_ p: DocumentProperties, _ d: Binding<PropertiesDraft>) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            DocPropertyRow("File") { PathText(p.file) }
            if p.allowsModification {
                DocPropertyRow("Title") { TextField("Title", text: d.title).labelsHidden() }
                DocPropertyRow("Author") { TextField("Author", text: d.author).labelsHidden() }
                DocPropertyRow("Subject") { TextField("Subject", text: d.subject, axis: .vertical).lineLimit(1...4).labelsHidden() }
                DocPropertyRow("Keywords") { TextField("Keywords", text: d.keywords, axis: .vertical).lineLimit(1...4).labelsHidden() }
            } else {
                DocPropertyRow("Title") { ValueText(p.title) }
                DocPropertyRow("Author") { ValueText(p.author) }
                DocPropertyRow("Subject") { ValueText(p.subject) }
                DocPropertyRow("Keywords") { ValueText(p.keywords) }
            }
            DocPropertyRow("Application") { ValueText(p.application ?? "") }
            DocPropertyRow("PDF producer") { ValueText(p.producer ?? "") }
        }
        .textFieldStyle(.soft)
        .padding(.top, 4)
    }

    private func initialView(_ p: DocumentProperties, _ d: Binding<PropertiesDraft>) -> some View {
        let v = d.initialView
        let pages = Int(p.pageCount)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            GridRow { SectionHeading(title: String(localized: "Layout and Magnification")).gridCellColumns(2) }
            DocPropertyRow("Navigation tab") {
                Picker("Navigation tab", selection: v.navigation) {
                    Text("Page Only").tag(NavigationTab.pageOnly)
                    Text("Bookmarks Panel and Page").tag(NavigationTab.bookmarks)
                    Text("Pages Panel and Page").tag(NavigationTab.pages)
                    Text("Attachments Panel and Page").tag(NavigationTab.attachments)
                    Text("Layers Panel and Page").tag(NavigationTab.layers)
                }
                .labelsHidden().fixedSize()
            }
            DocPropertyRow("Page layout") {
                Picker("Page layout", selection: v.layout) {
                    Text("Default").tag(OpeningLayout.default)
                    Text("Single Page").tag(OpeningLayout.singlePage)
                    Text("Single Page Continuous").tag(OpeningLayout.singlePageContinuous)
                    Text("Two-Up (Facing)").tag(OpeningLayout.twoUp)
                    Text("Two-Up Continuous (Facing)").tag(OpeningLayout.twoUpContinuous)
                    Text("Two-Up (Cover Page)").tag(OpeningLayout.twoUpCoverPage)
                    Text("Two-Up Continuous (Cover Page)").tag(OpeningLayout.twoUpContinuousCoverPage)
                }
                .labelsHidden().fixedSize()
            }
            DocPropertyRow("Magnification") {
                Picker("Magnification", selection: v.magnification) {
                    Text("Default").tag(OpeningMagnification.default)
                    Text("Actual Size").tag(OpeningMagnification.actualSize)
                    Text("Fit Page").tag(OpeningMagnification.fitPage)
                    Text("Fit Width").tag(OpeningMagnification.fitWidth)
                    Text("Fit Height").tag(OpeningMagnification.fitHeight)
                    Text("Fit Visible").tag(OpeningMagnification.fitVisible)
                    ForEach(Self.percents(including: v.wrappedValue.magnification), id: \.self) { percent in
                        Text("\(Int(percent))%").tag(OpeningMagnification.percent(percent: percent))
                    }
                }
                .labelsHidden().fixedSize()
            }
            DocPropertyRow("Open to page") {
                HStack(spacing: 6) {
                    TextField("Open to page", value: Binding(get: { Int(v.wrappedValue.page) + 1 }, set: { v.wrappedValue.page = UInt32(min(max($0, 1), max(pages, 1)) - 1) }), format: .number)
                        .labelsHidden().frame(width: 60).textFieldStyle(.soft)
                    Stepper("Open to page", value: Binding(get: { Int(v.wrappedValue.page) + 1 }, set: { v.wrappedValue.page = UInt32(min(max($0, 1), max(pages, 1)) - 1) }), in: 1...max(pages, 1))
                        .labelsHidden()
                    Text("of \(pages)").foregroundStyle(.secondary)
                }
            }
            GridRow { SectionHeading(title: String(localized: "Window Options")).gridCellColumns(2) }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Resize window to initial page", isOn: v.fitWindow)
                    Toggle("Center window on screen", isOn: v.centerWindow)
                    Toggle("Open in Full Screen mode", isOn: v.fullScreen)
                    Picker("Show:", selection: v.displayTitle) {
                        Text("File Name").tag(false)
                        Text("Document Title").tag(true)
                    }
                    .pickerStyle(.radioGroup).horizontalRadioGroupLayout().fixedSize()
                }
            }
            GridRow { SectionHeading(title: String(localized: "User Interface Options")).gridCellColumns(2) }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Hide menu bar", isOn: v.hideMenubar)
                    Toggle("Hide toolbars", isOn: v.hideToolbar)
                    Toggle("Hide window controls", isOn: v.hideWindowUi)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!p.allowsModification)
    }

    static func percents(including m: OpeningMagnification) -> [Double] {
        var list: [Double] = [50, 75, 125, 150, 200]
        if case .percent(let p) = m, !list.contains(p) { list.append(p) }
        return list
    }

    private func security(_ p: DocumentProperties) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            if let s = p.security {
                DocPropertyRow("Security method") { ValueText(String(localized: "Password security")) }
                DocPropertyRow("Encryption") { ValueText(s.encryption) }
                DocPropertyRow("Opened with") {
                    switch s.openedWith {
                    case .pending: ValueText(String(localized: "— (protection is applied when you save)"))
                    case .owner: ValueText(String(localized: "Owner password (no restrictions apply)"))
                    case .user: ValueText(String(localized: "User password"))
                    }
                }
                if p.allowsSecurityChange || p.canUnlock {
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        HStack {
                            if p.canUnlock { Button("Unlock…") { link("protect.unlock") } }
                            Button("Change settings…") { link("protect.password") }
                            Button("Remove security") { link("protect.remove") }
                        }
                    }
                }
                DocPropertyRow("Printing") {
                    switch s.printing {
                    case .notAllowed: ValueText(String(localized: "Not allowed"))
                    case .highResolution: ValueText(String(localized: "High resolution"))
                    case .lowResolution: ValueText(String(localized: "Low resolution"))
                    }
                }
                DocPropertyRow("Changing the document") { ValueText(Self.allowed(s.changing)) }
                DocPropertyRow("Document assembly") { ValueText(Self.allowed(s.assembly)) }
                DocPropertyRow("Content copying") { ValueText(Self.allowed(s.copying)) }
                DocPropertyRow("Content copying for accessibility") { ValueText(Self.allowed(s.copyingForAccessibility)) }
                DocPropertyRow("Commenting") { ValueText(Self.allowed(s.commenting)) }
                DocPropertyRow("Filling of form fields") { ValueText(Self.allowed(s.fillingForms)) }
            } else {
                DocPropertyRow("Security method") { ValueText(String(localized: "No security")) }
                DocPropertyRow("Restrictions") { ValueText(String(localized: "None — everything is allowed")) }
                if p.allowsSecurityChange {
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        Button("Protect using password…") { link("protect.password") }
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    static func allowed(_ b: Bool) -> String { b ? String(localized: "Allowed") : String(localized: "Not allowed") }
    static func yes(_ b: Bool) -> String { b ? String(localized: "Yes") : String(localized: "No") }

    /// A button that runs another command (upstream `req.link_command`): the dialog closes first.
    private func link(_ command: String) {
        dismiss()
        let model = model
        Task { @MainActor in model.run(command) }
    }

    private func fonts(_ p: DocumentProperties) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            if p.fonts.isEmpty {
                DocPropertyRow("Fonts") { ValueText(String(localized: "No fonts are referenced by the pages.")) }
            }
            ForEach(Array(p.fonts.enumerated()), id: \.offset) { _, f in
                GridRow {
                    Text(f.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(f.name)
                        .frame(minWidth: 140, alignment: .leading)
                    ValueText(Self.fontDetail(f))
                }
            }
        }
        .padding(.top, 4)
    }

    static func fontDetail(_ f: FontRow) -> String {
        var detail = f.kind
        if let e = f.encoding { detail += " · \(e)" }
        detail += f.subset ? " · " + String(localized: "Embedded subset") : (f.embedded ? " · " + String(localized: "Embedded") : " · " + String(localized: "Not embedded (substituted)"))
        return detail
    }

    private func custom(_ p: DocumentProperties, _ d: Binding<PropertiesDraft>) -> some View {
        let name = customName
        let value = customValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let listed = d.wrappedValue.custom.firstIndex { $0.name == name }
        let refused = name.isEmpty ? nil : model.engine.customKeyProblem(name: name)
        let unlisted = !name.isEmpty && listed == nil && !p.custom.contains { $0.name == name } && ((try? model.engine.hasInfoEntry(document: model.activeTab?.id ?? 0, key: name)) ?? false)
        let editable = p.allowsModification && refused == nil && !name.contains("\u{FFFD}")
        let room = d.wrappedValue.custom.count < 256 && p.custom.count < 256
        let canAdd = editable && room && listed == nil && !unlisted && !name.isEmpty && !value.isEmpty
        let canUpdate = editable && !value.isEmpty && listed.map { d.wrappedValue.custom[$0].value != value } == true
        let canDelete = editable && listed != nil
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            DocPropertyRow("Name:") { TextField("Name:", text: $customName).labelsHidden().frame(maxWidth: 420) }
            DocPropertyRow("Value:") { TextField("Value:", text: $customValue).labelsHidden().frame(maxWidth: 420) }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                HStack {
                    Button("Add") {
                        d.wrappedValue.custom.append(CustomProperty(name: name, value: value))
                        customName = ""
                        customValue = ""
                    }
                    .disabled(!canAdd)
                    Button("Update") { if let i = listed { d.wrappedValue.custom[i].value = value } }
                        .disabled(!canUpdate)
                    Button("Delete") {
                        if let i = listed { d.wrappedValue.custom.remove(at: i) }
                        customName = ""
                        customValue = ""
                    }
                    .disabled(!canDelete)
                }
                .help(refused.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "")
            }
            if d.wrappedValue.custom.isEmpty {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text("None").foregroundStyle(.secondary)
                }
            }
            ForEach(d.wrappedValue.custom, id: \.name) { property in
                GridRow {
                    Button {
                        customName = property.name
                        customValue = property.value
                    } label: {
                        Text(property.name)
                            .fontWeight(property.name == name ? .semibold : .regular)
                            .lineLimit(1).truncationMode(.middle)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(property.name == name ? Palette.selectionFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(property.name)
                    Text(property.value).textSelection(.enabled).frame(maxWidth: 420, alignment: .leading)
                }
            }
        }
        .textFieldStyle(.soft)
        .disabled(!p.allowsModification)
        .padding(.top, 4)
    }

    private func advanced(_ p: DocumentProperties, _ d: Binding<PropertiesDraft>) -> some View {
        let units = Preferences.shared.units
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 10) {
            DocPropertyRow("PDF version") { ValueText(p.pdfVersion) }
            DocPropertyRow("Location") { PathText(p.location ?? "") }
            DocPropertyRow("File size") { ValueText("\(Self.humanSize(p.fileSize)) (\(Self.byteCount(p.fileSize)))") }
            DocPropertyRow("Page size") { ValueText(units.size(p.pageWidth, p.pageHeight)) }
            DocPropertyRow("Number of pages") { ValueText("\(p.pageCount)") }
            DocPropertyRow("Tagged PDF") { ValueText(Self.yes(p.tagged)) }
            DocPropertyRow("Form fields") { ValueText("\(p.formFields)") }
            DocPropertyRow("Comments") { ValueText("\(p.comments)") }
            DocPropertyRow("Layers") { ValueText("\(p.layers)") }
            DocPropertyRow("Attachments") { ValueText("\(p.attachments)") }
            DocPropertyRow("JavaScript") { ValueText(Self.yes(p.javascript)) }
            if p.revisions > 1 {
                DocPropertyRow("Revisions") {
                    FlowRow {
                        Text("\(p.revisions)")
                        ForEach(Array((1..<Int(p.revisions)).reversed().prefix(12)), id: \.self) { n in
                            Button("View revision \(n)") { openRevision(n) }
                                .controlSize(.small)
                                .help("Open the file as it was saved then")
                        }
                    }
                }
            }
            DocPropertyRow("Binding") {
                Picker("Binding", selection: d.initialView.rightToLeft) {
                    Text("Left Edge").tag(false)
                    Text("Right Edge").tag(true)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().fixedSize()
                .disabled(!p.allowsModification)
            }
            DocPropertyRow("Language") {
                TextField("e.g. en-US", text: Binding(get: { d.wrappedValue.initialView.language ?? "" }, set: { d.wrappedValue.initialView.language = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }))
                    .labelsHidden().frame(width: 160).textFieldStyle(.soft)
                    .disabled(!p.allowsModification)
            }
            DocPropertyRow("Repairs") { ValueText(p.repairLog.isEmpty ? String(localized: "None") : "\(p.repairLog.count)") }
            if !p.repairLog.isEmpty {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    DisclosureGroup("Repair log", isExpanded: $showRepairLog) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(p.repairLog.enumerated()), id: \.offset) { _, line in
                                Text(line).font(Typography.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    private func openRevision(_ n: Int) {
        guard let t = model.activeTab else { return }
        do {
            let summary = try model.engine.openSavedRevision(document: t.id, n: UInt32(n))
            let tab = DocumentTab(summary: summary, url: nil, engine: model.engine)
            model.tabs.append(tab)
            dismiss()
            model.activate(tab.id)
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    static func humanSize(_ n: UInt64) -> String {
        if n >= 1 << 20 { return String(format: "%.1f MB", Double(n) / Double(1 << 20)) }
        if n >= 1 << 10 { return String(format: "%.1f KB", Double(n) / Double(1 << 10)) }
        return byteCount(n)
    }

    static func byteCount(_ n: UInt64) -> String {
        n == 1 ? String(localized: "1 byte") : String(localized: "\(n.formatted()) bytes")
    }

    @ViewBuilder
    private var spaceAudit: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What takes up the space in this file, by kind of content.").foregroundStyle(.secondary)
            if let audit {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    auditRow(String(localized: "Description"), String(localized: "Bytes"), String(localized: "Percentage"), header: true, stripe: false)
                    ForEach(Array(audit.enumerated()), id: \.offset) { i, r in
                        auditRow(r.label, "\(r.bytes)", String(format: "%.2f%%", r.percent), header: false, stripe: i % 2 == 0)
                    }
                    auditRow(String(localized: "Total"), "\(audit.reduce(UInt64(0)) { $0 + $1.bytes })", "100.00%", header: false, stripe: audit.count % 2 == 0, bold: true)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.top, 4)
    }

    private func auditRow(_ a: String, _ b: String, _ c: String, header: Bool, stripe: Bool, bold: Bool = false) -> some View {
        GridRow {
            auditCell(Text(a), header: header, stripe: stripe, bold: bold).frame(maxWidth: .infinity, alignment: .leading)
            auditCell(Text(b).monospacedDigit(), header: header, stripe: stripe, bold: bold).gridColumnAlignment(.trailing)
            auditCell(Text(c).monospacedDigit(), header: header, stripe: stripe, bold: bold).gridColumnAlignment(.trailing)
        }
    }

    private func auditCell(_ text: Text, header: Bool, stripe: Bool, bold: Bool) -> some View {
        text
            .fontWeight(bold ? .semibold : .regular)
            .foregroundStyle(header ? .secondary : .primary)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(stripe ? Palette.hover.opacity(0.5) : .clear)
    }
}

/// A label / value row of a properties grid.
struct DocPropertyRow<Value: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder var value: Value

    init(_ label: LocalizedStringKey, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).frame(minWidth: 140, alignment: .leading).gridColumnAlignment(.leading)
            value.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A read-only value: document data, selectable, "—" when empty.
struct ValueText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        if text.isEmpty {
            Text("—").foregroundStyle(.secondary)
        } else {
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A file name or path: read left to right, truncated in the middle, full text on hover.
struct PathText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        if text.isEmpty {
            Text("—").foregroundStyle(.secondary)
        } else {
            Text(text).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(text)
                .environment(\.layoutDirection, .leftToRight)
                .frame(maxWidth: 420, alignment: .leading)
        }
    }
}

/// Wraps its children onto new lines when they don't fit (revision buttons).
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 420
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            line = max(line, size.height)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}
