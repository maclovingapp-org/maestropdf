import AppKit
import SwiftUI

/// A finished recognition under review (upstream `ocr_verify.rs`, Correct recognized text).
/// The review itself (corrections, removals, verified words and pages, the user dictionary,
/// undo, page accept and reject, re-reads) lives in the engine; this keeps what the screen
/// shows: the page, the selected word, the correction field and the page preview.
@MainActor
@Observable
final class OcrReviewModel {
    /// The review's id (the recognition job's).
    let id: UInt64
    let document: UInt64
    var snapshot: OcrReviewSnapshot
    /// The shown page: an index into `snapshot.pages`.
    var current = 0
    var selected: OcrWordKey?
    /// The correction field's contents.
    var correction = ""
    var suggestions: [String] = []
    /// A region drawn on the source page (page view space), for "Re-OCR this region".
    var region: CGRect?
    var focus: OcrPane = .pages
    /// The source page's render.
    var preview: (page: UInt32, image: CGImage, pointWidth: CGFloat)?

    init(id: UInt64, document: UInt64, snapshot: OcrReviewSnapshot) {
        self.id = id
        self.document = document
        self.snapshot = snapshot
    }

    /// Open the review of a finished recognition job.
    static func open(job: UInt64, document: UInt64, engine: Engine) throws -> OcrReviewModel {
        let snapshot = try engine.ocrReviewOpen(jobId: job, options: CP.state.ocr.options, dictionaryDir: dictionaryFolder.path)
        return OcrReviewModel(id: job, document: document, snapshot: snapshot)
    }

    /// The per-language user dictionaries (upstream keeps them beside Recovery).
    static var dictionaryFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Maestro PDF/Dictionary", isDirectory: true)
    }

    var page: OcrReviewPage? { snapshot.pages.indices.contains(current) ? snapshot.pages[current] : nil }

    func word(_ key: OcrWordKey) -> OcrReviewWord? {
        guard let p = snapshot.pages.first(where: { $0.page == key.page }), p.words.indices.contains(Int(key.word)) else { return nil }
        return p.words[Int(key.word)]
    }

    /// Accept is offered while anything is left to write (or was written page by page).
    var canAccept: Bool { snapshot.wordCount > 0 || snapshot.pages.contains(where: \.applied) }

    func select(_ key: OcrWordKey, engine: Engine) {
        selected = key
        if let i = snapshot.pages.firstIndex(where: { $0.page == key.page }) { current = i }
        correction = word(key)?.text ?? ""
        suggestions = (try? engine.ocrReviewSuggestions(review: id, page: key.page, word: key.word)) ?? []
    }

    func showPage(_ index: Int) {
        guard snapshot.pages.indices.contains(index) else { return }
        current = index
        region = nil
        if let s = selected, s.page != snapshot.pages[index].page { selected = nil }
    }

    /// Take a step's result: the new review, and a word that is gone is deselected.
    func apply(_ step: OcrReviewStep, engine: Engine) {
        snapshot = step.snapshot
        if let key = step.select {
            select(key, engine: engine)
        } else if let s = selected {
            if word(s) == nil {
                selected = nil
            } else {
                correction = word(s)?.text ?? correction
                suggestions = (try? engine.ocrReviewSuggestions(review: id, page: s.page, word: s.word)) ?? []
            }
        }
        if !snapshot.pages.indices.contains(current) { current = max(0, snapshot.pages.count - 1) }
    }
}

/// The four panes; Ctrl+Tab moves the focus between them.
enum OcrPane: CaseIterable {
    case pages, source, text, inspector

    var next: OcrPane {
        switch self {
        case .pages: .source
        case .source: .text
        case .text: .inspector
        case .inspector: .pages
        }
    }
}

enum ConfidenceBandView {
    static func color(_ confidence: Float) -> Color {
        if confidence < 0 { return .secondary }
        if confidence >= 90 { return Palette.success }
        if confidence >= 70 { return Palette.warning }
        return Palette.danger
    }
}

/// Correct recognized text: the toolbar (settings, Run OCR, Cancel, Accept, Reject, Page
/// verified, uncertain-word navigation, Exit), the info strip, and four panes: Pages, Source
/// page, Recognized text and Word (upstream `ocr_verify::show`). It is a workspace that replaces
/// the page canvas while open, as the upstream app's screen takes over the window; dialogs, the progress
/// card and toasts still show above it.
struct OcrReviewWorkspace: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: OcrPane?
    /// Recognition failed (RecoverableError): the cause, until the next run.
    @State private var runError: String?

    var body: some View {
        @Bindable var state = CP.state
        let review = state.review
        VStack(spacing: 0) {
            toolbar(review)
            Divider()
            HStack(spacing: 0) {
                pane(.pages, String(localized: "Pages")) { pagesPane(review) }
                    .frame(width: 190)
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    infoStrip(review)
                    pane(.source, String(localized: "Source page")) { sourcePane(review) }
                    legend
                    Text(statusLine(review))
                        .font(Typography.secondary)
                        .foregroundStyle(isError(review) ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.pasteboard)
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    pane(.text, String(localized: "Recognized text")) { textPane(review) }
                        .frame(maxHeight: 220)
                    pane(.inspector, String(localized: "Word")) { inspector(review) }
                }
                .frame(width: 340)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.window)
        .background(shortcuts(review))
        // Closing the last document leaves Home; the screen does not come back over the next one.
        .onDisappear { if model.tabs.isEmpty { OcrVerify.close(model) } }
        .task(id: review?.snapshot.rereading == true) { await pollReread() }
        .onChange(of: focused) { _, new in if let new { review?.focus = new } }
    }

    // MARK: Panes

    private func pane<Content: View>(_ which: OcrPane, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        let isFocused = CP.state.review?.focus == which
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Typography.sectionHeading)
                .foregroundStyle(isFocused ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .underline(isFocused, color: Palette.accent)
                .accessibilityAddTraits(.isHeader)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(which == .source ? 0 : 10)
        .focusable()
        .focused($focused, equals: which)
        .focusEffectDisabled()
        .overlay {
            if isFocused, focused == which {
                RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous).strokeBorder(Palette.accent.opacity(0.6), lineWidth: 2).padding(2).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func toolbar(_ review: OcrReviewModel?) -> some View {
        @Bindable var state = CP.state
        let running = state.isRunning(.ocr)
        let rereading = review?.snapshot.rereading == true
        let unavailable = ocrUnavailableReason(engine: state.ocr.options.engine)
        let count = model.tab(review?.document ?? 0)?.pageCount ?? model.activeTab?.pageCount ?? 1
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Correct recognized text").font(Typography.title)
                Spacer(minLength: 8)
                Picker("Language", selection: $state.ocr.options.language) {
                    ForEach(VisionOCR.languages(for: state.ocr.options.engine), id: \.id) { Text(verbatim: $0.label).tag($0.id) }
                }
                .fixedSize()
                .help("Language")
                Picker("Engine", selection: $state.ocr.options.engine) {
                    Text("Automatic").tag(OcrEngineKind.auto).help("Apple Vision, with Tesseract as a second opinion when it is installed")
                    Text("Apple Vision").tag(OcrEngineKind.ocrs).help("macOS text recognition, on this Mac")
                    Text("Tesseract").tag(OcrEngineKind.tesseract).help("The tesseract program, run as an external process")
                }
                .onChange(of: state.ocr.options.engine) { _, engine in VisionOCR.fitLanguage(&state.ocr.options.language, to: engine) }
                .fixedSize()
                .help("Engine")
                Picker("Strategy", selection: $state.ocr.options.strategy) {
                    Text("Primary only").tag(OcrStrategyKind.primaryOnly)
                    Text("Confidence weighted").tag(OcrStrategyKind.confidenceWeighted)
                    Text("ROVER vote").tag(OcrStrategyKind.roverVote)
                }
                .fixedSize()
                .help("Strategy")
                Picker("Output", selection: $state.ocr.options.editable) {
                    Text("Searchable Image (Exact)").tag(false)
                    Text("Editable text").tag(true)
                }
                .fixedSize()
                .help("Output")
            }
            .labelsHidden()
            HStack(spacing: 10) {
                Toggle("Auto-rotate", isOn: $state.ocr.options.autoRotate).help("Turns pages scanned sideways or upside down upright before reading")
                Toggle("Deskew", isOn: $state.ocr.options.deskew).help("Straightens skewed text lines before reading")
                Toggle("Denoise", isOn: $state.ocr.options.denoise).help("A 3×3 median filter against scan speckle")
                Toggle("Binarize", isOn: $state.ocr.options.binarize).help("Sauvola binarization: ink to black, paper to white")
                Divider().frame(height: 18)
                Picker("Pages", selection: $state.ocr.pages) {
                    Text("All pages").tag(OcrPagesChoice.all)
                    Text("Current page").tag(OcrPagesChoice.current)
                    Text("From").tag(OcrPagesChoice.range)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
                .fixedSize()
                ProtectPageNumberField(value: $state.ocr.from, max: count, isEnabled: state.ocr.pages == .range, label: String(localized: "From page"))
                Text("to")
                ProtectPageNumberField(value: $state.ocr.to, max: count, isEnabled: state.ocr.pages == .range, label: String(localized: "To page"))
                Spacer(minLength: 8)
            }
            .toggleStyle(.checkbox)
            HStack(spacing: 8) {
                PillButton(title: String(localized: "Run OCR"), isPrimary: true) { runOcr() }
                    .disabled(unavailable != nil || running || rereading)
                    .help(unavailable ?? String(localized: "Recognize the pages again"))
                if running {
                    PillButton(title: String(localized: "Cancel")) {
                        if let j = state.jobs.first(where: { $0.kind == .ocr }) { state.cancel(j.id, engine: model.engine) }
                    }
                }
                if rereading, let review {
                    PillButton(title: String(localized: "Cancel re-read")) { try? model.engine.ocrReviewCancelReread(review: review.id) }
                }
                PillButton(title: String(localized: "Accept")) { accept() }
                    .disabled(review?.canAccept != true)
                PillButton(title: String(localized: "Reject")) { reject() }
                    .disabled(review == nil)
                Divider().frame(height: 18)
                Toggle("Page verified", isOn: Binding(get: { review?.page?.verified ?? false }, set: { _ in togglePageVerified() }))
                    .toggleStyle(.checkbox)
                    .disabled(review?.page == nil)
                    .help("Mark this page as reviewed (Ctrl+T)")
                Button { step(forward: false) } label: { Label("Previous uncertain", icon: "chevron.left") }
                    .disabled(review == nil)
                    .help("Shift+F8: the previous word to review")
                Button { step(forward: true) } label: { Label("Next uncertain", icon: "chevron.right") }
                    .disabled(review == nil)
                    .help("F8: next word to review; Shift+F8 goes back")
                Spacer(minLength: 8)
                Button { exit() } label: { Label("Exit", icon: "xmark") }
                    .help("Close the review; Run OCR reads again")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func infoStrip(_ review: OcrReviewModel?) -> some View {
        let s = review?.snapshot
        let mean: Float? = review?.page.flatMap { p in
            let c = p.words.filter { !$0.removed && $0.confidence >= 0 }.map(\.confidence)
            return c.isEmpty ? nil : c.reduce(0, +) / Float(c.count)
        }
        let pageText = review.flatMap { r in r.snapshot.pages.isEmpty ? nil : "\(r.current + 1) / \(r.snapshot.pages.count)" } ?? "—"
        return HStack(spacing: 24) {
            stat(String(localized: "PAGE"), pageText)
            stat(String(localized: "AVG CONFIDENCE"), mean.map { "\(Int($0.rounded()))%" } ?? "—")
            stat(String(localized: "LOW-CONFIDENCE WORDS"), s.map { "\($0.suspectCount)" } ?? "—")
            stat(String(localized: "VERIFIED %"), s.map { "\($0.verifiedPercent)%" } ?? "—")
            stat(String(localized: "ENGINE · STRATEGY"), engineLabel)
            Spacer(minLength: 0)
        }
    }

    private var engineLabel: String {
        let o = CP.state.ocr.options
        let engine = switch o.engine { case .auto: String(localized: "Automatic"); case .ocrs: "ocrs"; case .tesseract: "Tesseract" }
        let strategy = switch o.strategy {
        case .primaryOnly: String(localized: "Primary only")
        case .confidenceWeighted: String(localized: "Confidence weighted")
        case .roverVote: String(localized: "ROVER vote")
        }
        return "\(engine) · \(strategy)"
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(Typography.sectionHeading).foregroundStyle(.secondary)
            Text(value).font(Typography.body).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var legend: some View {
        HStack(spacing: 10) {
            Text("CONFIDENCE").font(Typography.sectionHeading)
            legendRow(Palette.success, String(localized: "HIGH (>= 90%)"))
            legendRow(Palette.warning, String(localized: "MEDIUM (70-89%)"))
            legendRow(Palette.danger, String(localized: "LOW (< 70%)"))
        }
    }

    private func legendRow(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(color.opacity(0.2)).overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(color.opacity(0.6)))
                .frame(width: 12, height: 12)
            Text(title).font(Typography.secondary).foregroundStyle(.secondary)
        }
    }

    private func statusLine(_ review: OcrReviewModel?) -> String {
        if let runError { return runError }
        if let job = CP.state.jobs.first(where: { $0.kind == .ocr }) { return job.status.label }
        if let review { return review.snapshot.message }
        return String(localized: "Run OCR to review the recognized text.")
    }

    private func isError(_ review: OcrReviewModel?) -> Bool { runError != nil || review?.snapshot.failed == true }

    private func pagesPane(_ review: OcrReviewModel?) -> some View {
        Group {
            if let review, !review.snapshot.pages.isEmpty {
                List(selection: Binding(get: { review.current }, set: { if let i = $0 { review.showPage(i) } })) {
                    ForEach(review.snapshot.pages.indices, id: \.self) { i in
                        let p = review.snapshot.pages[i]
                        let live = p.words.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.count
                        let suspects = p.words.filter { $0.suspect && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.count
                        HStack(spacing: 6) {
                            Text("Page \(p.page + 1)").lineLimit(1)
                            if p.skipped != nil {
                                Text("skipped").font(Typography.secondary).foregroundStyle(.secondary)
                            } else if p.verified {
                                Image(icon: "checkmark.circle.fill").foregroundStyle(Palette.success).accessibilityLabel("Verified")
                            }
                            if p.applied {
                                Image(icon: "arrow.down.doc").foregroundStyle(.secondary).help("Applied to the document").accessibilityLabel("Applied")
                            }
                            Spacer(minLength: 4)
                            Text("\(live)").font(Typography.secondary).foregroundStyle(suspects > 0 ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.secondary)).monospacedDigit()
                        }
                        .help(suspects > 0 ? String(localized: "\(suspects) word(s) to review") : "")
                        .tag(i)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            } else {
                EmptyStateView(symbol: "doc.text.magnifyingglass", message: String(localized: "No pages yet"))
            }
        }
    }

    @ViewBuilder private func sourcePane(_ review: OcrReviewModel?) -> some View {
        if let review, let page = review.page, let tab = model.tab(review.document), tab.summary.pages.indices.contains(Int(page.page)) {
            OcrSourcePage(review: review, page: page, info: tab.summary.pages[Int(page.page)],
                          onReread: reread, onAcceptPage: acceptPage, onRejectPage: rejectPage)
        } else if let job = CP.state.jobs.first(where: { $0.kind == .ocr }) {
            VStack(spacing: 10) {
                ProgressView(value: Double(job.status.fraction)).frame(width: 280)
                Text(job.status.label).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(symbol: "text.viewfinder", message: String(localized: "Run OCR to review the recognized text."),
                           detail: String(localized: "Low-confidence words are marked so you can check them first."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func textPane(_ review: OcrReviewModel?) -> some View {
        if let review, let page = review.page {
            if let skipped = page.skipped {
                Text(skipped).font(Typography.secondary).foregroundStyle(.secondary)
            } else if page.words.isEmpty {
                Text("OCR complete — no text recognized on this page.").font(Typography.secondary).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    FlowLayout(spacing: 3) {
                        ForEach(page.words.indices, id: \.self) { w in
                            wordChip(review, page: page, index: w)
                        }
                    }
                    .padding(.bottom, 6)
                }
            }
        } else {
            Text("Nothing recognized yet.").font(Typography.secondary).foregroundStyle(.secondary)
        }
    }

    private func wordChip(_ review: OcrReviewModel, page: OcrReviewPage, index: Int) -> some View {
        let w = page.words[index]
        let key = OcrWordKey(page: page.page, word: UInt32(index))
        let selected = review.selected == key
        return Button {
            review.select(key, engine: model.engine)
        } label: {
            Text(w.text)
                .font(Typography.secondary)
                .strikethrough(w.removed)
                .underline(w.corrected && !w.removed)
                .foregroundStyle(w.removed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(selected ? Palette.selectionFill : Color.clear))
        }
        .buttonStyle(.plain)
        .help(w.confidence >= 0 ? String(localized: "Confidence \(Int(w.confidence))%") : String(localized: "No confidence reported"))
    }

    @ViewBuilder private func inspector(_ review: OcrReviewModel?) -> some View {
        if let review, let key = review.selected {
            if let w = review.word(key) {
                @Bindable var review = review
                VStack(alignment: .leading, spacing: 8) {
                    OcrWordZoom(review: review, word: w)
                    let conf = w.confidence >= 0 ? "\(Int(w.confidence.rounded()))%" : "—"
                    let state = w.removed ? String(localized: "removed") : w.corrected ? String(localized: "corrected") : w.verified ? String(localized: "verified") : String(localized: "unreviewed")
                    Text("\(key.word + 1) · \(conf) · \(w.source) · \(state)")
                        .font(Typography.secondary)
                        .foregroundStyle(ConfidenceBandView.color(w.confidence))
                    TextField("Corrected text (Enter commits)", text: $review.correction)
                        .textFieldStyle(.soft)
                        .onSubmit { correct(review.correction) }
                        .accessibilityLabel("Corrected text")
                    HStack(spacing: 6) {
                        Button("Remove") { run { try model.engine.ocrReviewSetRemoved(review: review.id, page: key.page, word: key.word, removed: true) } }
                            .disabled(w.removed)
                        Button("Restore") { run { try model.engine.ocrReviewSetRemoved(review: review.id, page: key.page, word: key.word, removed: false) } }
                            .disabled(!w.removed)
                        Button("+ Dictionary") { run { try model.engine.ocrReviewAddToDictionary(review: review.id, page: key.page, word: key.word) } }
                            .help("Add the word to the \(review.snapshot.language) dictionary, so it no longer asks for review")
                        Toggle("Verified", isOn: Binding(get: { w.wordVerified }, set: { on in
                            run { try model.engine.ocrReviewSetWordVerified(review: review.id, page: key.page, word: key.word, on: on) }
                        }))
                        .toggleStyle(.checkbox)
                    }
                    .controlSize(.small)
                    Button("Undo") { undo() }
                        .controlSize(.small)
                        .disabled(!review.snapshot.canUndo)
                        .help("Undo the last review change (Ctrl+Z)")
                    if !review.suggestions.isEmpty {
                        HStack(spacing: 6) {
                            Text("Suggestions").font(Typography.secondary).foregroundStyle(.secondary)
                            FlowLayout(spacing: 4) {
                                ForEach(review.suggestions, id: \.self) { s in
                                    Button(s) { correct(s) }.controlSize(.small)
                                }
                            }
                        }
                    }
                }
            } else {
                Text("The selected word is gone; choose another").font(Typography.secondary).foregroundStyle(.secondary)
            }
        } else {
            Text("Select a word on the page to inspect it").font(Typography.secondary).foregroundStyle(.secondary)
        }
    }

    /// F8 / Shift+F8, Ctrl+T, Ctrl+Tab and ⌘Z (the review's own undo while the field is idle).
    private func shortcuts(_ review: OcrReviewModel?) -> some View {
        let f8 = KeyEquivalent(Character(UnicodeScalar(NSF8FunctionKey)!))
        return ZStack {
            Button("") { step(forward: true) }.keyboardShortcut(f8, modifiers: [])
            Button("") { step(forward: false) }.keyboardShortcut(f8, modifiers: .shift)
            Button("") { togglePageVerified() }.keyboardShortcut("t", modifiers: .control)
            Button("") { cycleFocus() }.keyboardShortcut(.tab, modifiers: .control)
            Button("") { undo() }.keyboardShortcut("z", modifiers: .command).disabled(review?.snapshot.canUndo != true)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Actions

    private func run(_ work: () throws -> OcrReviewStep) {
        guard let review = CP.state.review else { return }
        do {
            let step = try work()
            review.apply(step, engine: model.engine)
            if let summary = step.summary { CP.update(model, document: summary.id, summary) }
            if let toast = step.toast { model.toast(toast) }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    private func correct(_ text: String) {
        guard let review = CP.state.review, let key = review.selected else { return }
        run { try model.engine.ocrReviewCorrect(review: review.id, page: key.page, word: key.word, text: text) }
    }

    private func undo() {
        guard let review = CP.state.review else { return }
        run { try model.engine.ocrReviewUndo(review: review.id) }
    }

    private func togglePageVerified() {
        guard let review = CP.state.review, let page = review.page else { return }
        run { try model.engine.ocrReviewSetPageVerified(review: review.id, page: page.page, on: !page.verified) }
    }

    private func step(forward: Bool) {
        guard let review = CP.state.review else { return }
        if let key = try? model.engine.ocrReviewNextUncertain(review: review.id, from: review.selected, forward: forward) {
            review.select(key, engine: model.engine)
        }
    }

    private func cycleFocus() {
        guard let review = CP.state.review else { return }
        review.focus = review.focus.next
        focused = review.focus
    }

    private func reread(_ region: CGRect?) {
        guard let review = CP.state.review, let page = review.page else { return }
        let r = region.map { [Float($0.minX), Float($0.minY), Float($0.maxX), Float($0.maxY)] }
        run { try model.engine.ocrReviewReread(review: review.id, page: page.page, region: r) }
    }

    private func acceptPage() {
        guard let review = CP.state.review, let page = review.page else { return }
        run { try model.engine.ocrReviewAcceptPage(review: review.id, page: page.page) }
    }

    private func rejectPage() {
        guard let review = CP.state.review, let page = review.page else { return }
        run { try model.engine.ocrReviewRejectPage(review: review.id, page: page.page) }
    }

    /// While a re-read runs, look for its result every 200 ms.
    private func pollReread() async {
        while let review = CP.state.review, review.snapshot.rereading, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard CP.state.review === review else { return }
            run { try model.engine.ocrReviewPoll(review: review.id) }
        }
    }

    private func runOcr() {
        CP.state.ocr.save()
        guard let tab = model.tab(CP.state.review?.document ?? 0) ?? model.activeTab else { return }
        let state = CP.state
        var d = state.ocr
        d.to = min(max(d.to, 1), tab.pageCount)
        d.from = min(max(d.from, 1), d.to)
        state.ocr = d
        runError = nil
        do {
            let job = try model.engine.startOcr(document: tab.id, pages: d.pageList(current: tab.currentPage), options: d.options)
            state.track(job, kind: .ocr, engine: model.engine) { status in
                if status.failed {
                    runError = status.message ?? String(localized: "Recognize text failed")
                    model.engine.forgetJob(jobId: job)
                    return
                }
                do {
                    let next = try OcrReviewModel.open(job: job, document: tab.id, engine: model.engine)
                    if let old = CP.state.review { model.engine.ocrReviewClose(review: old.id) }
                    CP.state.review = next
                } catch {
                    runError = error.bridgeMessage
                }
            }
        } catch {
            runError = error.bridgeMessage
        }
    }

    private func accept() {
        guard let review = CP.state.review else { return }
        let editable = CP.state.ocr.options.editable
        var path: String?
        if editable {
            let name = (try? model.engine.ocrEditableName(document: review.document)) ?? "document_ocr.pdf"
            guard let url = CP.savePanel(name: name, types: [.pdf], folder: CP.folder(of: model.tab(review.document))) else { return }
            path = url.path
        }
        do {
            let outcome = try model.engine.ocrReviewAccept(review: review.id, editable: editable, editablePath: path)
            if let summary = outcome.summary { CP.update(model, document: summary.id, summary) }
            if !outcome.message.isEmpty { model.toast(outcome.message) }
            if outcome.review {
                review.snapshot = (try? model.engine.ocrReviewState(review: review.id)) ?? review.snapshot
            } else {
                CP.state.review = nil
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    private func reject() {
        guard let review = CP.state.review else { return }
        model.engine.ocrReviewClose(review: review.id)
        CP.state.review = nil
        model.toast(String(localized: "OCR results rejected."))
    }

    /// Exit keeps the review: Correct recognized text opens it again where it was.
    private func exit() {
        OcrVerify.close(model)
    }
}

/// Opening and closing the Correct recognized text workspace (upstream `ocr_verify.open`).
@MainActor
enum OcrVerify {
    /// The workspace key (`CommandRouter.workspace`) and `AppModel.workspaceOverride` value.
    static let key = "ocr-verify"

    static func open(_ model: AppModel) {
        if model.activeDialog == CPDialog.recognize { model.activeDialog = nil }
        model.workspaceOverride = key
    }

    static func close(_ model: AppModel) {
        if model.workspaceOverride == key { model.workspaceOverride = nil }
    }

    static func isOpen(_ model: AppModel) -> Bool { model.workspaceOverride == key }
}

/// The SOURCE PAGE pane: the page with a box per recognized word, coloured by confidence band.
/// A click selects the word under the pointer; a drag draws the region to re-read. Its
/// context menu re-reads the region or the page, and accepts or rejects the page.
struct OcrSourcePage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    let review: OcrReviewModel
    let page: OcrReviewPage
    let info: PageSummary
    let onReread: (CGRect?) -> Void
    let onAcceptPage: () -> Void
    let onRejectPage: () -> Void
    @State private var dragStart: CGPoint?
    @State private var dragNow: CGPoint?

    var body: some View {
        GeometryReader { geo in
            let size = CGSize(width: CGFloat(info.width), height: CGFloat(info.height))
            let s = max(min(geo.size.width / max(size.width, 1), geo.size.height / max(size.height, 1)), 0.01)
            let shown = CGSize(width: size.width * s, height: size.height * s)
            let origin = CGPoint(x: (geo.size.width - shown.width) / 2, y: (geo.size.height - shown.height) / 2)
            ZStack(alignment: .topLeading) {
                Group {
                    if let preview = review.preview, preview.page == page.page {
                        Image(decorative: preview.image, scale: 1).resizable().interpolation(.high)
                    } else {
                        Rectangle().fill(.white)
                    }
                }
                .frame(width: shown.width, height: shown.height)
                .shadow(color: Palette.pageShadow, radius: 2, y: 1)
                .offset(x: origin.x, y: origin.y)
                Canvas { gc, _ in
                    draw(&gc, origin: origin, scale: s)
                }
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { v in
                        if dragStart == nil { dragStart = v.startLocation }
                        dragNow = v.location
                    }
                    .onEnded { v in
                        defer { dragStart = nil; dragNow = nil }
                        let r = CGRect(x: min(v.startLocation.x, v.location.x), y: min(v.startLocation.y, v.location.y),
                                       width: abs(v.location.x - v.startLocation.x), height: abs(v.location.y - v.startLocation.y))
                            .intersection(CGRect(origin: origin, size: shown))
                        if !r.isNull, r.width * r.height > 36 {
                            let region = CGRect(x: (r.minX - origin.x) / s, y: (r.minY - origin.y) / s, width: r.width / s, height: r.height / s)
                            review.region = region.width > 0 && region.height > 0 ? region : nil
                        } else {
                            click(at: v.location, origin: origin, scale: s)
                        }
                    }
            )
            .contextMenu { menu }
            .task(id: "\(page.page)-\(model.tab(review.document)?.revision ?? 0)-\(Int(geo.size.width))") {
                await render(width: geo.size.width)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Source page \(page.page + 1)"))
            .accessibilityHint(Text("Click a word to inspect it; drag a rectangle to re-read part of the page"))
        }
    }

    @ViewBuilder private var menu: some View {
        let rereading = review.snapshot.rereading
        Button("Re-OCR this region") { if let r = review.region { onReread(r) } }
            .disabled(rereading || review.region == nil)
        Button("Re-OCR entire page") { onReread(nil) }
            .disabled(rereading)
        Divider()
        Button("Accept entire page", action: onAcceptPage)
        Button("Reject entire page", action: onRejectPage)
        Divider()
        Text("Click a word to inspect it; drag a rectangle to re-read part of the page")
    }

    private func quad(_ w: OcrReviewWord, origin: CGPoint, scale s: CGFloat) -> [CGPoint] {
        guard w.quad.count == 8 else { return [] }
        return stride(from: 0, to: 8, by: 2).map { CGPoint(x: origin.x + CGFloat(w.quad[$0]) * s, y: origin.y + CGFloat(w.quad[$0 + 1]) * s) }
    }

    private func draw(_ gc: inout GraphicsContext, origin: CGPoint, scale s: CGFloat) {
        for (i, w) in page.words.enumerated() {
            let q = quad(w, origin: origin, scale: s)
            guard q.count == 4 else { continue }
            var path = Path()
            path.addLines(q)
            path.closeSubpath()
            if w.removed {
                gc.fill(path, with: .color(.black.opacity(0.12)))
                var strike = Path()
                strike.move(to: q[0])
                strike.addLine(to: q[2])
                gc.stroke(strike, with: .color(.secondary), lineWidth: 1)
                continue
            }
            let band = ConfidenceBandView.color(w.confidence)
            if w.confidence >= 0 { gc.fill(path, with: .color(band.opacity(0.2))) }
            let key = OcrWordKey(page: page.page, word: UInt32(i))
            if review.selected == key {
                gc.stroke(path, with: .color(Palette.marker), lineWidth: 2)
            } else if w.corrected {
                gc.stroke(path, with: .color(.primary), lineWidth: 1.5)
            } else {
                gc.stroke(path, with: .color(w.confidence >= 0 ? band.opacity(0.6) : .secondary.opacity(0.5)), lineWidth: w.confidence >= 0 ? 1 : 0.5)
            }
        }
        var regions: [CGRect] = []
        if let r = review.region { regions.append(CGRect(x: origin.x + r.minX * s, y: origin.y + r.minY * s, width: r.width * s, height: r.height * s)) }
        if let a = dragStart, let b = dragNow, hypot(b.x - a.x, b.y - a.y) > 3 {
            regions.append(CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)))
        }
        for r in regions { gc.stroke(Path(r), with: .color(Palette.marker), lineWidth: 1.5) }
    }

    private func click(at p: CGPoint, origin: CGPoint, scale s: CGFloat) {
        for (i, w) in page.words.enumerated() where !w.removed {
            let q = quad(w, origin: origin, scale: s)
            guard q.count == 4 else { continue }
            var path = Path()
            path.addLines(q)
            path.closeSubpath()
            if path.contains(p) {
                review.select(OcrWordKey(page: page.page, word: UInt32(i)), engine: model.engine)
                return
            }
        }
    }

    private func render(width: CGFloat) async {
        let engine = model.engine
        let (doc, number) = (review.document, page.page)
        let px = UInt32(min(max(width * displayScale, 200), 2400))
        let results = await Task.detached { (try? engine.renderThumbnails(document: doc, pages: [number], width: px)) ?? [] }.value
        if let r = results.first, r.error == nil, let image = PageRenderer.makeImage(r) {
            review.preview = (number, image, CGFloat(info.width))
        }
    }
}

/// The ZOOM: a magnified crop of the selected word out of the page preview.
struct OcrWordZoom: View {
    let review: OcrReviewModel
    let word: OcrReviewWord

    var body: some View {
        if let crop = cropped {
            Image(decorative: crop.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: crop.size.width, height: crop.size.height)
                .overlay(Rectangle().strokeBorder(Palette.marker, lineWidth: 1))
                .accessibilityLabel(Text("The word on the page"))
        }
    }

    private var cropped: (image: CGImage, size: CGSize)? {
        guard let preview = review.preview, let key = review.selected, preview.page == key.page, word.rect.count == 4,
              let page = review.page, page.page == key.page else { return nil }
        let img = preview.image
        guard preview.pointWidth > 0 else { return nil }
        // Preview pixels per point.
        let k = CGFloat(img.width) / preview.pointWidth
        let (x0, y0, x1, y1) = (CGFloat(word.rect[0]) * k, CGFloat(word.rect[1]) * k, CGFloat(word.rect[2]) * k, CGFloat(word.rect[3]) * k)
        let (mw, mh) = (max(x1 - x0, 8) * 0.5, max(y1 - y0, 8) * 0.6)
        let rect = CGRect(x: max(x0 - mw, 0), y: max(y0 - mh, 0), width: 0, height: 0)
        let crop = CGRect(x: rect.minX, y: rect.minY, width: min(x1 + mw, CGFloat(img.width)) - rect.minX, height: min(y1 + mh, CGFloat(img.height)) - rect.minY)
        guard crop.width >= 1, crop.height >= 1, let out = img.cropping(to: crop.integral) else { return nil }
        // At most 300 × 90 points.
        let z = min(300 / crop.width, 90 / crop.height, 3)
        return (out, CGSize(width: crop.width * z, height: crop.height * z))
    }
}

/// Words laid out in lines, wrapping like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing
            line = max(line, size.height)
        }
        return CGSize(width: width, height: y + line)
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
