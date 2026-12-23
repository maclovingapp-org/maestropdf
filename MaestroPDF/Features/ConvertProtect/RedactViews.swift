import SwiftUI
import UniformTypeIdentifiers

/// Redact a PDF's left panel: the catalogue items, then Acrobat's footer with the mark count,
/// Clear all and Redact all (upstream `panels/tools.rs`).
struct RedactToolPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let marks = markCount
        VStack(spacing: 0) {
            ToolDetailPanel(groupID: "redact")
            Divider().padding(.horizontal, Metrics.rowInset)
            HStack(spacing: 8) {
                if marks > 0 {
                    Text(marks == 1 ? String(localized: "1 mark") : String(localized: "\(marks) marks"))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                PillButton(title: String(localized: "Clear all")) { model.run("redact.clear") }
                    .disabled(marks == 0)
                PillButton(title: String(localized: "Redact all"), isPrimary: true) { model.run("redact.apply") }
                    .disabled(marks == 0)
            }
            .controlSize(.regular)
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 10)
        }
    }

    private var markCount: UInt32 {
        guard let tab = model.activeTab else { return 0 }
        _ = tab.summary.annotationCount
        return (try? model.engine.redactionMarkCount(document: tab.id)) ?? 0
    }
}

/// The Redact tool on a page: drag across text to mark it (the text highlights as it would be
/// marked), elsewhere to mark a box (upstream `redact_ui::page_input`).
struct RedactOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var start: CGPoint?
    @State private var current: CGPoint?
    /// The drag began on text: the lines the release would mark (overlay rectangles).
    @State private var textPreview: [CGRect]?
    @State private var overText = false

    var body: some View {
        if model.quickTool == .redact, model.activeTab?.id == context.tab.id {
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                if let textPreview {
                    ForEach(Array(textPreview.enumerated()), id: \.offset) { _, r in
                        Rectangle()
                            .fill(Palette.textSelection)
                            .frame(width: r.width, height: r.height)
                            .offset(x: r.minX, y: r.minY)
                    }
                    .allowsHitTesting(false)
                } else if let start, let current {
                    let r = CGRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(current.x - start.x), height: abs(current.y - start.y))
                    Rectangle()
                        .fill(Palette.danger.opacity(0.12))
                        .overlay(Rectangle().strokeBorder(Palette.danger, lineWidth: 1.5))
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    overText = start == nil ? isText(p) : overText
                    (overText ? NSCursor.iBeam : NSCursor.crosshair).set()
                case .ended:
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .local)
                    .onChanged { value in
                        if start == nil {
                            start = value.startLocation
                            textPreview = isText(value.startLocation) ? [] : nil
                        }
                        current = value.location
                        if textPreview != nil { textPreview = preview(from: value.startLocation, to: value.location) }
                    }
                    .onEnded { value in
                        defer { start = nil; current = nil; textPreview = nil }
                        mark(from: value.startLocation, to: value.location)
                    }
            )
            .accessibilityLabel(Text("Redaction area on page \(context.page + 1)"))
        }
    }

    private func isText(_ p: CGPoint) -> Bool {
        let v = context.viewSpacePoint(p)
        return (try? model.engine.redactPointIsText(document: context.tab.id, page: UInt32(context.page), x: Float(v.x), y: Float(v.y))) ?? false
    }

    /// The text a drag from `a` to `b` would mark, as overlay rectangles.
    private func preview(from a: CGPoint, to b: CGPoint) -> [CGRect] {
        let va = context.viewSpacePoint(a), vb = context.viewSpacePoint(b)
        let flat = (try? model.engine.redactDragPreview(document: context.tab.id, page: UInt32(context.page),
                                                        start: [Float(va.x), Float(va.y)], end: [Float(vb.x), Float(vb.y)])) ?? []
        return RedactGeometry.rects(flat).map {
            context.overlayRect(x0: $0.minX, y0: $0.minY, x1: $0.maxX, y1: $0.maxY)
        }
    }

    private func mark(from a: CGPoint, to b: CGPoint) {
        guard context.scale > 0 else { return }
        let va = context.viewSpacePoint(a), vb = context.viewSpacePoint(b)
        let start = [Float(va.x), Float(va.y)]
        let end = [Float(vb.x), Float(vb.y)]
        let look = CP.state.redactPrefs.look
        let page = UInt32(context.page)
        let id = context.tab.id
        do {
            if let summary = try model.engine.redactDrag(document: id, page: page, start: start, end: end, look: look) {
                CP.update(model, document: id, summary)
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}

enum RedactGeometry {
    /// Flat (x, y, width, height) runs from the engine as rectangles; a partial run is dropped.
    static func rects(_ flat: [Float]) -> [CGRect] {
        stride(from: 0, to: flat.count - flat.count % 4, by: 4).map {
            CGRect(x: CGFloat(flat[$0]), y: CGFloat(flat[$0 + 1]), width: CGFloat(flat[$0 + 2]), height: CGFloat(flat[$0 + 3]))
        }
    }
}

/// Redact pages ("Mark Page Range").
struct RedactPagesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let count = model.activeTab?.pageCount ?? 1
        DialogScaffold(symbol: "doc.on.doc", tint: .pink, title: String(localized: "Mark page range"),
                       subtitle: String(localized: "Marks whole pages for redaction."), width: 480) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Pages", selection: $state.redactPages.current) {
                    Text("Current page").tag(true)
                    HStack(spacing: 6) {
                        Text("Pages from")
                        ProtectPageNumberField(value: $state.redactPages.from, max: count, isEnabled: !state.redactPages.current, label: String(localized: "From page"))
                        Text("to")
                        ProtectPageNumberField(value: $state.redactPages.to, max: count, isEnabled: !state.redactPages.current, label: String(localized: "To page"))
                        Text("of \(count)")
                    }
                    .tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { dismiss() }, primary: apply)
        }
    }

    private func apply() {
        guard let tab = model.activeTab else { return }
        var d = CP.state.redactPages
        d.to = max(d.to, d.from)
        CP.state.redactPages = d
        let pages: [UInt32] = d.current ? [UInt32(tab.currentPage)] : (max(d.from, 1)...min(d.to, tab.pageCount)).map { UInt32($0 - 1) }
        let look = CP.state.redactPrefs.look
        CP.edit(model) { engine, id in try engine.redactPages(document: id, pages: pages, look: look) }
        dismiss()
    }
}

/// Find text and redact.
struct RedactSearchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false

    var body: some View {
        @Bindable var state = CP.state
        let mode = state.redactSearch.mode
        DialogScaffold(symbol: "text.magnifyingglass", tint: .pink, title: String(localized: "Find text and redact"),
                       subtitle: String(localized: "Marks every match of words, phrases or patterns for redaction."), width: 500) {
            VStack(alignment: .leading, spacing: 8) {
                radio(.phrase, String(localized: "Single word or phrase"))
                TextField("Text to find", text: $state.redactSearch.text)
                    .textFieldStyle(.soft)
                    .disabled(mode != .phrase)
                    .onSubmit(search)
                    .padding(.leading, 20)
                radio(.words, String(localized: "Multiple words or phrases"))
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $state.redactSearch.words)
                        .font(Typography.body)
                        .frame(height: 84)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(Palette.content, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.separator))
                        .overlay(alignment: .topLeading) {
                            if state.redactSearch.words.isEmpty {
                                Text("One word or phrase per line").foregroundStyle(.tertiary).padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("Words or phrases to redact")
                    HStack {
                        Button("Import list…", action: importList)
                        Text("\(redactionWordCount(words: state.redactSearch.words)) word(s) or phrase(s)")
                            .font(Typography.secondary).foregroundStyle(.secondary)
                    }
                }
                .disabled(mode != .words)
                .padding(.leading, 20)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Whole words only", isOn: $state.redactSearch.wholeWords)
                    Toggle("Case-sensitive", isOn: $state.redactSearch.caseSensitive)
                }
                .disabled(mode == .patterns)
                .padding(.leading, 20)
                radio(.patterns, String(localized: "Patterns"))
                Picker("Patterns", selection: $state.redactSearch.pattern) {
                    ForEach(redactionPatterns(), id: \.id) { Text(LocalizedStringKey($0.label)).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 240)
                .disabled(mode != .patterns)
                .padding(.leading, 20)
                CPNote(text: String(localized: "Text in images isn’t found; recognise text (OCR) first."))
                if let found = state.redactFound {
                    Text(found == 0 ? String(localized: "No matches.") : String(localized: "\(found) match(es) marked for redaction."))
                        .foregroundStyle(.secondary)
                }
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Mark all"), primaryEnabled: !busy, cancel: { dismiss() }, primary: search)
        }
    }

    private func radio(_ value: RedactSearchMode, _ title: String) -> some View {
        Button {
            CP.state.redactSearch.mode = value
        } label: {
            HStack(spacing: 6) {
                Image(icon: CP.state.redactSearch.mode == value ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(CP.state.redactSearch.mode == value ? Palette.accent : .secondary)
                Text(title)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(CP.state.redactSearch.mode == value ? [.isSelected, .isButton] : .isButton)
    }

    private func importList() {
        guard let url = CP.filesPanel(message: String(localized: "Import a word list"), types: [.plainText, .commaSeparatedText]).first else { return }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path), (attributes[.size] as? Int ?? 0) <= 1 << 20,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            model.toast(String(localized: "Couldn’t read \(url.lastPathComponent)"))
            return
        }
        let words = CP.state.redactSearch.words
        CP.state.redactSearch.words = words.isEmpty ? text : words + "\n" + text
    }

    private func search() {
        guard let tab = model.activeTab, !busy else { return }
        let engine = model.engine
        let id = tab.id
        let search = CP.state.redactSearch.search
        let look = CP.state.redactPrefs.look
        busy = true
        Task {
            let result = await Task.detached { () -> Result<RedactSearchResult, Error> in
                do { return .success(try engine.redactSearch(document: id, search: search, look: look)) } catch { return .failure(error) }
            }.value
            busy = false
            switch result {
            case .success(let r):
                CP.state.redactFound = r.found
                CP.update(model, document: id, r.summary)
            case .failure(let error):
                model.toast(error.bridgeMessage)
            }
        }
    }
}

/// Redaction Tool Properties: the redacted result and its overlay text on the left, the mark's
/// own look on the right.
struct RedactPropertiesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let p = state.redactPrefs
        let on = p.useOverlay
        let sets = redactionCodeSets()
        let set = sets.first { $0.id == p.codeSet } ?? sets.first
        DialogScaffold(symbol: "slider.horizontal.3", tint: .pink, title: String(localized: "Redaction tool properties"),
                       subtitle: String(localized: "Sets how redacted areas and redaction marks look."), width: 940) {
            HStack(alignment: .top, spacing: 28) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Redacted area fill colour:")
                        Toggle("No colour", isOn: Binding(get: { CP.state.redactPrefs.fill == nil }, set: { CP.state.redactPrefs.fill = $0 ? nil : [0, 0, 0] }))
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        SwatchRow(color: Binding(get: { CP.state.redactPrefs.fill ?? [0, 0, 0] }, set: { CP.state.redactPrefs.fill = $0 }),
                                  label: String(localized: "Redacted area fill colour"))
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Toggle("Use overlay text", isOn: $state.redactPrefs.useOverlay)
                    }
                    GridRow {
                        radio(!p.useCode, String(localized: "Custom text:")) { CP.state.redactPrefs.useCode = false }.disabled(!on)
                        TextField("Custom text", text: $state.redactPrefs.overlay).textFieldStyle(.soft).frame(width: 220)
                            .labelsHidden().disabled(!on || p.useCode)
                    }
                    GridRow {
                        radio(p.useCode, String(localized: "Redaction code:")) { CP.state.redactPrefs.useCode = true }.disabled(!on)
                        Picker("Redaction code set", selection: Binding(get: { CP.state.redactPrefs.codeSet }, set: { new in
                            if new != CP.state.redactPrefs.codeSet { CP.state.redactPrefs.codeSet = new; CP.state.redactPrefs.codes = [] }
                        })) {
                            ForEach(sets, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden().fixedSize().disabled(!on || !p.useCode)
                    }
                    if let set {
                        GridRow(alignment: .top) {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(68), alignment: .leading), count: 4), alignment: .leading, spacing: 4) {
                                ForEach(set.codes, id: \.self) { code in
                                    Toggle(code, isOn: Binding(get: { CP.state.redactPrefs.codes.contains(code) }, set: { picked in
                                        CP.state.redactPrefs.codes.removeAll { $0 == code }
                                        if picked { CP.state.redactPrefs.codes.append(code) }
                                    }))
                                    .font(Typography.secondary)
                                }
                            }
                            .frame(width: 290, alignment: .leading)
                            .disabled(!on || !p.useCode)
                        }
                    }
                    GridRow {
                        Text("Font:")
                        Picker("Font", selection: $state.redactPrefs.font) {
                            ForEach(redactionOverlayFonts(), id: \.id) { Text($0.label).tag($0.id) }
                        }
                        .labelsHidden().fixedSize().disabled(!on)
                    }
                    GridRow {
                        Text("Font size:")
                        HStack {
                            Toggle("Auto-size text to fit redaction region", isOn: Binding(get: { CP.state.redactPrefs.size <= 0 },
                                                                                           set: { CP.state.redactPrefs.size = $0 ? 0 : 10 }))
                            if p.size > 0 {
                                TextField("Font size", value: Binding(get: { CP.state.redactPrefs.size }, set: { CP.state.redactPrefs.size = min(max($0, 2), 144) }),
                                          format: .number)
                                    .labelsHidden().textFieldStyle(.soft).frame(width: 50)
                                Text("pt").foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!on)
                    }
                    GridRow(alignment: .center) {
                        Text("Font colour:")
                        SwatchRow(color: $state.redactPrefs.color, isEnabled: on, label: String(localized: "Font colour"))
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Toggle("Repeat overlay text", isOn: $state.redactPrefs.repeatText).disabled(!on)
                    }
                    GridRow {
                        Text("Text alignment:")
                        Picker("Text alignment", selection: $state.redactPrefs.align) {
                            Text("Left").tag(UInt8(0))
                            Text("Center").tag(UInt8(1))
                            Text("Right").tag(UInt8(2))
                        }
                        .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().disabled(!on)
                    }
                }
                .frame(width: 450, alignment: .leading)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Redaction mark appearance").font(Typography.bodyEmphasis)
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow(alignment: .center) {
                            Text("Outline colour:")
                            SwatchRow(color: $state.redactPrefs.outline, label: String(localized: "Outline colour"))
                        }
                        GridRow(alignment: .top) {
                            Text("Fill colour:")
                            VStack(alignment: .leading, spacing: 4) {
                                SwatchRow(color: $state.redactPrefs.hoverFill, label: String(localized: "Fill colour"))
                                CPNote(text: String(localized: "Shown while the pointer is over a mark."))
                            }
                        }
                        GridRow {
                            Text("Opacity:")
                            SliderField(title: String(localized: "Opacity"),
                                        value: Binding(get: { CP.state.redactPrefs.opacity * 100 }, set: { CP.state.redactPrefs.opacity = min(max($0 / 100, 0.1), 1) }),
                                        range: 10...100, step: 1, unit: "%")
                                .frame(width: 230)
                        }
                        GridRow {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                            Toggle("Make properties default", isOn: $state.redactPrefs.remember)
                        }
                    }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: cancel, primary: ok)
        }
    }

    private func radio(_ on: Bool, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(icon: on ? "largecircle.fill.circle" : "circle").foregroundStyle(on ? Palette.accent : .secondary)
                Text(title)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
    }

    private func ok() {
        let prefs = CP.state.redactPrefs
        if prefs.remember { prefs.save() }
        CP.state.redactBefore = nil
        dismiss()
    }

    private func cancel() {
        if let before = CP.state.redactBefore { CP.state.redactPrefs = before }
        CP.state.redactBefore = nil
        dismiss()
    }
}

/// Apply redactions: the warning and the save note.
struct RedactApplySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let marks = model.activeTab.flatMap { try? model.engine.redactionMarkCount(document: $0.id) } ?? 0
        DialogScaffold(symbol: "eraser", tint: .pink, title: String(localized: "Apply redactions"),
                       subtitle: String(localized: "Removes the marked content from the document."), width: 500) {
            VStack(alignment: .leading, spacing: 6) {
                Text(marks == 1
                     ? String(localized: "You are about to apply 1 redaction mark. Text, images and drawings under the marks, and comments and form fields that overlap them, are removed permanently.")
                     : String(localized: "You are about to apply \(marks) redaction marks. Text, images and drawings under the marks, and comments and form fields that overlap them, are removed permanently."))
                    .fixedSize(horizontal: false, vertical: true)
                CPNote(text: String(localized: "Save the document afterwards: saving rewrites the whole file so no trace of the removed content stays in it."))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Apply"), destructive: true, cancel: { dismiss() }, primary: apply)
        }
    }

    private func apply() {
        guard let tab = model.activeTab else { return dismiss() }
        let marks = (try? model.engine.redactionMarkCount(document: tab.id)) ?? 0
        let toast = marks == 1 ? String(localized: "Applied 1 redaction mark. Save to remove the content from the file.")
            : String(localized: "Applied \(marks) redaction marks. Save to remove the content from the file.")
        do {
            tab.update(try model.engine.applyRedactions(document: tab.id))
            Suggestions.shared.redacted.insert(tab.id)
            model.refreshCommands()
            model.toast(toast)
            dismiss()
        } catch {
            // Refused: the marks stay. Offer the pages as pictures instead.
            let reason = error.bridgeMessage
            dismiss()
            guard marks > 0 else { return model.toast(reason) }
            Task { @MainActor in RedactAsImage.offer(model, document: tab.id, reason: reason) }
        }
    }
}

/// Redact as Image: when the content of a page can't be redacted safely, each marked page can
/// become a picture of itself with the marked areas removed. Its text is no longer text.
@MainActor
enum RedactAsImage {
    static func offer(_ model: AppModel, document: UInt64, reason: String) {
        let pages = (try? model.engine.redactionRefusedPages(document: document)) ?? []
        let marked = (try? model.engine.redactionMarkPages(document: document)) ?? []
        guard !pages.isEmpty else { return model.toast(reason) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "These marks can’t be applied to the page content")
        let list = pages.count == 1 ? String(localized: "page \(pages[0] + 1)")
            : String(localized: "pages \(ListFormatter.localizedString(byJoining: pages.map { String($0 + 1) }))")
        let others = marked.count > pages.count ? String(localized: " Marks on the other pages are applied as usual.") : ""
        alert.informativeText = String(localized: "\(reason.sentence)\n\nYou can redact \(list) as images instead: each becomes a picture of the page with the marked areas removed. Its text can no longer be selected, searched or copied, and comments and form fields on it become part of the picture.\(others)")
        alert.addButton(withTitle: String(localized: "Redact as Image"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let run = { (response: NSApplication.ModalResponse) in
            guard response == .alertFirstButtonReturn else { return }
            redact(model, document: document)
        }
        // On the document window, never on another one that happens to be key (Acknowledgements).
        if let window = model.window ?? NSApp.windows.first(where: { $0.title == "Maestro PDF" && $0.isVisible }) ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: run)
        } else {
            run(alert.runModal())
        }
    }

    private static func redact(_ model: AppModel, document: UInt64) {
        let engine = model.engine
        model.toast(String(localized: "Redacting as images…"))
        Task {
            let result = await Task.detached { () -> Result<DocumentSummary, Error> in
                do { return .success(try engine.redactAsImage(document: document)) } catch { return .failure(error) }
            }.value
            switch result {
            case .success(let summary):
                CP.update(model, document: document, summary)
                model.toast(String(localized: "Redacted as images. Save to remove the content from the file."))
            case .failure(let error):
                model.toast(error.bridgeMessage)
            }
        }
    }
}

private extension String {
    /// The engine's message as a sentence: a capital first and a full stop last.
    var sentence: String {
        guard let first else { return self }
        let s = first.uppercased() + dropFirst()
        return s.hasSuffix(".") ? s : s + "."
    }
}

/// Remove hidden information: each category with what was found.
struct RemoveHiddenSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let total = state.hidden.reduce(0) { $0 + Int($1.count) }
        let any = state.hidden.contains { $0.on && $0.count > 0 }
        DialogScaffold(symbol: "eye.slash", title: String(localized: "Remove hidden information"),
                       subtitle: String(localized: "Select the items to remove from this document."), width: 500) {
            VStack(alignment: .leading, spacing: 6) {
                VStack(spacing: 2) {
                    ForEach($state.hidden) { $row in
                        HStack {
                            Toggle(LocalizedStringKey(row.label), isOn: $row.on)
                            Spacer()
                            Text(row.count == 0 ? String(localized: "None found") : "\(row.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                        .frame(minHeight: 24)
                        .disabled(row.count == 0)
                    }
                }
                .padding(.vertical, 4)
                CPNote(text: String(localized: "Form fields are flattened: their values stay visible. Saving rewrites the whole file."))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Remove"), primaryEnabled: any && total > 0, destructive: true, cancel: { dismiss() }, primary: remove)
        }
    }

    private func remove() {
        let rows = CP.state.hidden.filter { $0.on && $0.count > 0 }
        let n = rows.reduce(0) { $0 + Int($1.count) }
        let toast = n == 1 ? String(localized: "Removed 1 hidden item. Save to remove them from the file.")
            : String(localized: "Removed \(n) hidden items. Save to remove them from the file.")
        CP.edit(model, toast: toast) { engine, id in
            try engine.removeHidden(document: id, ids: rows.map(\.id))
        }
        dismiss()
    }
}

/// Sanitize document.
struct SanitizeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DialogScaffold(symbol: "checkmark.shield", title: String(localized: "Sanitize document"),
                       subtitle: String(localized: "Removes all hidden information and private data in one step."), width: 500) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Sanitizing removes hidden information from the document: metadata, file attachments, comments, form fields (flattened), hidden text and layers, bookmarks, links, actions and scripts, and private application data.")
                    .fixedSize(horizontal: false, vertical: true)
                CPNote(text: String(localized: "Save the document afterwards; saving rewrites the whole file so nothing removed stays in it."))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Sanitize"), destructive: true, cancel: { dismiss() }, primary: sanitize)
        }
    }

    private func sanitize() {
        CP.edit(model, toast: String(localized: "Document sanitized. Save to finish: saving rewrites the whole file.")) { engine, id in
            try engine.sanitize(document: id)
        }
        dismiss()
    }
}
