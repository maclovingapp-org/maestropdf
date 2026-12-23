import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Actions

/// Prepare for accessibility: checking, the report, fixes and tagging (upstream `a11y_ui`).
@MainActor
enum A11yActions {
    static func rule(_ id: String) -> A11yRuleInfo? { ReviewToolsStore.shared.rules.first { $0.id == id } }

    /// Check for accessibility: the options first, unless they are turned off.
    static func start(_ model: AppModel) {
        if ReviewToolsStore.shared.a11yOptions.showDialog {
            model.activeDialog = "review.a11y_options"
        } else {
            run(model)
        }
    }

    /// Run the full check with the current options and show the results.
    static func run(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let store = ReviewToolsStore.shared
        let o = store.a11yOptions
        let pages = max(tab.pageCount, 1)
        let to = min(max(o.to, 1), pages)
        let from = min(max(o.from, 1), to)
        let options = A11yCheckOptions(
            rules: Array(o.rules).sorted(), pages: o.allPages ? nil : (from - 1..<to).map { UInt32($0) },
            skipped: Array(store.a11ySkipped[tab.id] ?? []).sorted())
        let results: [A11yRuleResult]
        do {
            results = try model.engine.accessibilityCheck(document: tab.id, options: options)
        } catch {
            model.toast(error.reviewMessage)
            return
        }
        let sameOptions = store.a11y.options.map { $0.rules == options.rules && $0.pages == options.pages } ?? false
        store.a11y.previous = sameOptions && store.a11y.document == tab.id ? store.a11y.results : nil
        store.a11y.options = options
        store.a11y.document = tab.id
        store.a11y.results = results
        model.rightPanel = .accessibility
        model.lastRightPanel = .accessibility
        let failed = store.a11y.count(.failed), manual = store.a11y.count(.manual), skipped = store.a11y.count(.skipped)
        if failed == 0, manual == 0, skipped == 0 {
            model.toast(String(localized: "The checker found no problems in this document."))
        } else if failed == 1 {
            model.toast(String(localized: "The checker found 1 problem which may prevent the document from being fully accessible."))
        } else if failed > 1 {
            model.toast(String(localized: "The checker found \(failed) problems which may prevent the document from being fully accessible."))
        } else if manual > 0 {
            model.toast("\(String(localized: "Needs manual check")): \(manual)")
        } else {
            model.toast("\(String(localized: "Skipped")): \(skipped)")
        }
        if o.createReport { showReport(model) }
    }

    /// Find untagged content: the three tagging rules.
    static func findUntagged(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let store = ReviewToolsStore.shared
        let options = A11yCheckOptions(rules: ["tagged-content", "tagged-annotations", "tagged-form-fields"], pages: nil, skipped: [])
        do {
            let results = try model.engine.accessibilityCheck(document: tab.id, options: options)
            store.a11y.previous = nil
            store.a11y.options = options
            store.a11y.document = tab.id
            store.a11y.results = results
            model.rightPanel = .accessibility
            model.lastRightPanel = .accessibility
            let failed = store.a11y.count(.failed)
            model.toast(failed == 0 ? String(localized: "No untagged content was found.") : String(localized: "Found \(failed) untagged content problems."))
        } catch {
            model.toast(error.reviewMessage)
        }
    }

    /// Save the accessibility report (HTML) for the last check, checking first if needed.
    static func showReport(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let store = ReviewToolsStore.shared
        if store.a11y.document != tab.id || store.a11y.options == nil {
            let create = store.a11yOptions.createReport
            store.a11yOptions.createReport = false
            run(model)
            store.a11yOptions.createReport = create
        }
        guard store.a11y.document == tab.id, let options = store.a11y.options else { return }
        let date = Date.now.formatted(.iso8601.year().month().day())
        do {
            let html = try model.engine.accessibilityReportHtml(document: tab.id, options: options, date: date)
            var stem = tab.title
            for ext in [".pdf", ".PDF"] where stem.hasSuffix(ext) { stem = String(stem.dropLast(ext.count)) }
            let panel = NSSavePanel()
            panel.title = String(localized: "Save the accessibility report")
            panel.nameFieldStringValue = "\(stem) Accessibility Report.html"
            panel.allowedContentTypes = [.html]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try Data(html.utf8).write(to: url, options: .atomic)
        } catch {
            model.toast(error.reviewMessage)
        }
    }

    static func skip(_ model: AppModel, _ rule: String) {
        let store = ReviewToolsStore.shared
        guard let doc = store.a11y.document else { return }
        store.a11ySkipped[doc, default: []].insert(rule)
        if let i = store.a11y.results.firstIndex(where: { $0.rule == rule }) {
            store.a11y.results[i].status = .skipped
            store.a11y.results[i].findings = []
        }
    }

    static func fix(_ model: AppModel, _ rule: String) {
        guard let tab = model.activeTab else { return }
        // The language is chosen in Document Properties ▸ Advanced.
        if rule == "primary-language" { return openProperties(model, tab: "advanced") }
        do {
            tab.update(try model.engine.accessibilityFix(document: tab.id, rule: rule))
            model.refreshCommands()
        } catch {
            model.toast(error.reviewMessage)
            return
        }
        run(model)
        // The title can then be edited.
        if rule == "title" { openProperties(model, tab: "description") }
    }

    /// Document Properties at a tab (the Dialogs area's sheet; upstream `Dialog::Properties`).
    static func openProperties(_ model: AppModel, tab: String) {
        model.openProperties(PropertiesTab(rawValue: tab) ?? .description)
    }

    /// Turn to a finding's page and, when the checker located it, flash its box there.
    static func show(_ model: AppModel, page: UInt32, rect: DisplayRect?) {
        guard let tab = model.activeTab else { return }
        tab.go(to: Int(page))
        if let rect { ReviewFlash.shared.show(document: tab.id, page: Int(page), rect: rect) }
    }

    static func goToTag(_ model: AppModel, _ f: A11yFinding) {
        guard let tab = model.activeTab, let num = f.tagNum else { return }
        let id = TagID(num: num, generation: f.tagGeneration ?? 0)
        let tags = TagsData.tags(model, tab)
        guard tags.contains(where: { $0.tagID == id }) else {
            if let p = f.page { show(model, page: p, rect: f.rect) }
            return
        }
        if TagsData.select(model, tab, id) {
            model.rightPanel = .tags
            model.lastRightPanel = .tags
            if let p = f.page { show(model, page: p, rect: f.rect) }
        } else {
            model.toast(String(localized: "Save or revert changes before selecting another tag."))
        }
    }

    /// Add alternate text: the figures one by one.
    static func startAltText(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        let figures = (try? model.engine.figures(document: tab.id)) ?? []
        ReviewToolsStore.shared.altDraft = AltDraft(document: tab.id, figures: figures, index: 0, texts: figures.map { $0.alt ?? "" }, decorative: figures.map { _ in false })
        model.activeDialog = "review.alt_text"
    }

    /// Automatically tag PDF, then show the tags.
    static func autotag(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        do {
            tab.update(try model.engine.autotag(document: tab.id))
            model.refreshCommands()
            model.rightPanel = .tags
            model.lastRightPanel = .tags
        } catch {
            model.errorMessage = error.reviewMessage
        }
    }

    static func autotagFields(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        model.applyReviewEdit(tab) { try model.engine.autotagFormFields(document: tab.id) }
        model.rightPanel = .tags
        model.lastRightPanel = .tags
    }
}

// MARK: - Accessibility Checker panel

struct AccessibilityPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        VStack(spacing: 0) {
            InspectorHeader(title: RightPanel.accessibility.title)
            if let tab = model.activeTab, store.a11y.document == tab.id, store.a11y.options != nil {
                ScrollView { AccessibilityResults().padding(.horizontal, Metrics.panelPadding).padding(.bottom, 14) }
            } else {
                VStack(spacing: 10) {
                    EmptyStateView(symbol: Symbols.name(for: "accessibility"), message: String(localized: "This document hasn't been checked yet."))
                    PillButton(title: String(localized: "Check for accessibility"), isPrimary: true) { model.activeDialog = "review.a11y_options" }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

private struct AccessibilityResults: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        let a = store.a11y
        let failed = a.count(.failed), manual = a.count(.manual), skipped = a.count(.skipped)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(summary(failed: failed, manual: manual, skipped: skipped)).font(Typography.body).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Button("Report") { A11yActions.showReport(model) }.help("Show the accessibility report")
                Button("Check again") { A11yActions.run(model) }
            }
            .controlSize(.small)
            if failed > 0, manual > 0 {
                Text("\(String(localized: "Needs manual check")): \(manual)").font(Typography.secondary).foregroundStyle(.secondary)
            }
            if let previous = a.previous {
                DisclosureGroup("Compare") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach([A11yStatus.passed, .failed, .manual, .skipped], id: \.self) { status in
                            Text("\(a11yLabel(status)): \(a.count(status, in: previous)) → \(a.count(status))")
                        }
                        ForEach(a.results, id: \.rule) { current in
                            if let prior = previous.first(where: { $0.rule == current.rule }), prior.status != current.status || prior.findings.count != current.findings.count {
                                Text("\(A11yActions.rule(current.rule)?.name ?? current.rule): \(a11yLabel(prior.status)) (\(prior.findings.count)) → \(a11yLabel(current.status)) (\(current.findings.count))")
                            }
                        }
                    }
                    .font(Typography.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(Typography.body)
            }
            ForEach(store.categories, id: \.self) { category in
                CategorySection(category: category)
            }
        }
        .padding(.top, 4)
    }

    private func summary(failed: Int, manual: Int, skipped: Int) -> String {
        if failed == 0, manual == 0, skipped == 0 { return String(localized: "No issues found") }
        if failed == 1 { return String(localized: "1 issue") }
        if failed > 1 { return String(localized: "\(failed) issues") }
        if manual > 0 { return "\(String(localized: "Needs manual check")): \(manual)" }
        return "\(String(localized: "Skipped")): \(skipped)"
    }
}

func a11yLabel(_ status: A11yStatus) -> String {
    switch status {
    case .passed: String(localized: "Passed")
    case .failed: String(localized: "Failed")
    case .manual: String(localized: "Needs manual check")
    case .skipped: String(localized: "Skipped")
    }
}

private struct CategorySection: View {
    @Environment(AppModel.self) private var model
    let category: String

    var body: some View {
        let store = ReviewToolsStore.shared
        let results = store.a11y.results.filter { A11yActions.rule($0.rule)?.category == category }
        let issues = results.filter { $0.status == .failed }.count
        let open = !store.a11y.collapsed.contains(category)
        let head = issues == 0 ? category : (issues == 1 ? String(localized: "\(category) (1 issue)") : String(localized: "\(category) (\(issues) issues)"))
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if open { store.a11y.collapsed.insert(category) } else { store.a11y.collapsed.remove(category) }
            } label: {
                HStack(spacing: 6) {
                    Image(icon: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(width: 14)
                    Text(head).font(Typography.bodyEmphasis).foregroundStyle(issues > 0 ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.primary))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Metrics.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Collapse" : "Expand")
            .padding(.top, 6)
            if open {
                ForEach(results, id: \.rule) { RuleRow(result: $0) }
            }
        }
    }
}

private struct RuleRow: View {
    @Environment(AppModel.self) private var model
    let result: A11yRuleResult
    @State private var isHovered = false

    private var rule: A11yRuleInfo? { A11yActions.rule(result.rule) }

    var body: some View {
        let store = ReviewToolsStore.shared
        VStack(alignment: .leading, spacing: 2) {
            Button {
                if !result.findings.isEmpty {
                    if store.a11y.expanded.contains(result.rule) { store.a11y.expanded.remove(result.rule) } else { store.a11y.expanded.insert(result.rule) }
                }
            } label: {
                HStack(spacing: 6) {
                    statusIcon
                    Text("\(rule?.name ?? result.rule) - \(a11yLabel(result.status))")
                        .font(Typography.body)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 20)
                .padding(.vertical, 3)
                .padding(.trailing, 4)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isHovered ? Palette.hover.opacity(0.6) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .trackingHover($isHovered)
            .contextMenu { menu }
            if store.a11y.explain == result.rule, let explanation = rule?.explanation {
                Text(explanation).font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 42)
            }
            if store.a11y.expanded.contains(result.rule) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(result.findings.enumerated()), id: \.offset) { _, f in finding(f) }
                }
                .padding(.leading, 42)
                .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder private var menu: some View {
        let store = ReviewToolsStore.shared
        Button("Fix") { A11yActions.fix(model, result.rule) }
            .disabled(!(rule?.fixable ?? false) || result.status != .failed)
        Button("Skip Rule") { A11yActions.skip(model, result.rule) }
            .disabled(result.status == .skipped)
        Button("Explain") { store.a11y.explain = store.a11y.explain == result.rule ? nil : result.rule }
        Divider()
        Button("Check Again") { A11yActions.run(model) }
        Button("Show Report") { A11yActions.showReport(model) }
        Button("Options…") { model.activeDialog = "review.a11y_options" }
    }

    private var statusIcon: some View {
        let (symbol, color): (String, Color) = switch result.status {
        case .passed: ("checkmark.circle", Palette.success)
        case .failed: ("xmark.circle", Palette.danger)
        case .manual: ("questionmark.circle", Palette.warning)
        case .skipped: ("circle.dashed", Color.secondary)
        }
        return Image(icon: symbol).font(.system(size: 13)).foregroundStyle(color).frame(width: 16).accessibilityLabel(Text(a11yLabel(result.status)))
    }

    @ViewBuilder
    private func finding(_ f: A11yFinding) -> some View {
        if f.tagNum != nil {
            Button(f.message) { A11yActions.goToTag(model, f) }.buttonStyle(.textLink).font(Typography.secondary).help("Tags").multilineTextAlignment(.leading)
        } else if let p = f.page {
            Button(f.message) { A11yActions.show(model, page: p, rect: f.rect) }.buttonStyle(.textLink).font(Typography.secondary).help("Go to the page").multilineTextAlignment(.leading)
        } else {
            Text(f.message).font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Options sheet

struct A11yOptionsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        let pages = max(model.activeTab?.pageCount ?? 1, 1)
        let inCategory = store.rules.filter { $0.category == store.a11yOptions.category }
        DialogScaffold(symbol: Symbols.name(for: "accessibility"), title: String(localized: "Accessibility checker options"),
                       subtitle: String(localized: "Choose the pages and rules the Accessibility Checker uses."), width: 560) {
            Form {
                Section("Report Options") {
                    Toggle("Create accessibility report", isOn: $store.a11yOptions.createReport)
                }
                Section("Page Range") {
                    HStack(spacing: 6) {
                        Picker("Page Range", selection: $store.a11yOptions.allPages) {
                            Text("All pages in document").tag(true)
                            Text("Pages from").tag(false)
                        }
                        .pickerStyle(.radioGroup)
                        .horizontalRadioGroupLayout()
                        .labelsHidden()
                        TextField("From", value: $store.a11yOptions.from, format: .number).frame(width: 44).labelsHidden().disabled(store.a11yOptions.allPages)
                        Text("to")
                        TextField("To", value: $store.a11yOptions.to, format: .number).frame(width: 44).labelsHidden().disabled(store.a11yOptions.allPages)
                    }
                    .fixedSize()
                }
                Section("Checking Options (\(store.a11yOptions.rules.count) of 32 in all categories)") {
                    Picker("Category:", selection: $store.a11yOptions.category) {
                        ForEach(store.categories, id: \.self) { Text($0).tag($0) }
                    }
                    ForEach(inCategory, id: \.id) { rule in
                        Toggle(rule.description, isOn: Binding(
                            get: { store.a11yOptions.rules.contains(rule.id) },
                            set: { on in if on { store.a11yOptions.rules.insert(rule.id) } else { store.a11yOptions.rules.remove(rule.id) } }))
                    }
                    HStack {
                        Button("Select All") { store.a11yOptions.rules.formUnion(inCategory.map(\.id)) }
                        Button("Clear All") { store.a11yOptions.rules.subtract(inCategory.map(\.id)) }
                    }
                }
                Section {
                    Toggle("Show this dialog when the Checker starts", isOn: $store.a11yOptions.showDialog)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .toggleStyle(.checkbox)
            .frame(height: 470)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Start Checking"), cancel: { dismiss() }, primary: {
                dismiss()
                A11yActions.run(model)
            })
        }
        .onAppear {
            store.a11yOptions.to = min(max(store.a11yOptions.to, 1), pages)
            store.a11yOptions.from = min(max(store.a11yOptions.from, 1), store.a11yOptions.to)
        }
        .onChange(of: store.a11yOptions.to) { _, v in if v < 1 || v > pages { store.a11yOptions.to = min(max(v, 1), pages) } }
        .onChange(of: store.a11yOptions.from) { _, v in if v < 1 || v > store.a11yOptions.to { store.a11yOptions.from = min(max(v, 1), store.a11yOptions.to) } }
    }
}

// MARK: - Alternate text sheet

struct AltTextSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var preview: (index: Int, image: CGImage)?

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        let d = store.altDraft
        let n = d.figures.count
        DialogScaffold(symbol: "text.below.photo", title: String(localized: "Set alternate text"),
                       subtitle: String(localized: "Describe each tagged figure for screen readers."), width: 436) {
            VStack(alignment: .leading, spacing: 10) {
                if n == 0 {
                    Text("This document has no tagged figures.").font(Typography.body).foregroundStyle(.secondary)
                } else {
                    let i = min(d.index, n - 1)
                    let page = d.figures[i].page.map { String(localized: " on page \($0 + 1)") } ?? ""
                    Text("Figure \(i + 1) of \(n)\(page)").font(Typography.body).foregroundStyle(.secondary)
                    ZStack {
                        RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).fill(Palette.hover.opacity(0.5))
                        if let preview, preview.index == i {
                            Image(decorative: preview.image, scale: 2).resizable().interpolation(.high).aspectRatio(contentMode: .fit).padding(8)
                        } else {
                            Text("No preview").font(Typography.body).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 396, height: 236)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Alternate text").font(Typography.secondary).foregroundStyle(.secondary)
                        TextField("Alternate text", text: $store.altDraft.texts[i], prompt: Text("Describe the figure"), axis: .vertical)
                            .lineLimit(3...5)
                            .textFieldStyle(.soft)
                            .labelsHidden()
                            .frame(width: 396)
                    }
                    .disabled(d.decorative[i])
                    Toggle("Decorative figure", isOn: $store.altDraft.decorative[i]).toggleStyle(.checkbox)
                        .task(id: i) { loadPreview(i) }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            if n == 0 {
                DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"), cancel: { dismiss() }, primary: { dismiss() })
            } else {
                let i = min(d.index, n - 1)
                IconButton("chevron.left", help: "Previous figure") { store.altDraft.index -= 1 }.disabled(i == 0)
                IconButton("chevron.right", help: "Next figure") { store.altDraft.index += 1 }.disabled(i + 1 >= n)
                DialogButtons(primaryTitle: String(localized: "Save & Close"), cancel: { dismiss() }, primary: { save(); dismiss() })
            }
        }
    }

    private func loadPreview(_ i: Int) {
        let d = ReviewToolsStore.shared.altDraft
        guard let doc = d.document, d.figures.indices.contains(i), let page = d.figures[i].page, let rect = d.figures[i].rect else {
            preview = nil
            return
        }
        guard let pic = try? model.engine.renderFigureRegion(document: doc, page: page, rect: rect, maxWidth: 380 * 2, maxHeight: 220 * 2) else {
            preview = nil
            return
        }
        let image = PageRenderer.makeImage(RenderedImage(page: page, tag: 0, scale: 1, tileX: nil, tileY: nil, width: pic.width, height: pic.height, rgba: pic.rgba, error: nil))
        preview = image.map { (i, $0) }
    }

    /// Save & Close: one undo step for every change.
    private func save() {
        let d = ReviewToolsStore.shared.altDraft
        guard let doc = d.document, let tab = model.tab(doc) else { return }
        var changes: [AltTextChange] = []
        for (k, f) in d.figures.enumerated() {
            if d.decorative[k] {
                changes.append(AltTextChange(figure: f.num, alt: "", decorative: true))
            } else if d.texts[k].trimmingCharacters(in: .whitespacesAndNewlines) != (f.alt ?? "").trimmingCharacters(in: .whitespacesAndNewlines) {
                changes.append(AltTextChange(figure: f.num, alt: d.texts[k], decorative: false))
            }
        }
        guard !changes.isEmpty else { return }
        model.applyReviewEdit(tab) { try model.engine.setAlternateTexts(document: doc, changes: changes) }
    }
}
