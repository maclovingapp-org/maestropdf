import SwiftUI
import UniformTypeIdentifiers

/// Recognize Text (upstream `workflows/ocr_ui.rs`): Pages, Settings, Skip and Output folder.
struct RecognizeTextSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let pages = max(model.activeTab?.pageCount ?? 1, 1)
        let why = ocrUnavailableReason(engine: state.ocr.options.engine)
        DialogScaffold(symbol: "doc.viewfinder", title: String(localized: "Recognize text"),
                       subtitle: String(localized: "Finds the text in scanned pages so you can search, select and copy it."), width: 560) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    OcrPagesGroup(choice: $state.ocr.pages, from: $state.ocr.from, to: $state.ocr.to, count: pages)
                    CPGroup(title: String(localized: "Settings")) {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                            GridRow {
                                Text("Document language")
                                Picker("Document language", selection: $state.ocr.options.language) {
                                    ForEach(VisionOCR.languages(for: state.ocr.options.engine), id: \.id) { Text(verbatim: $0.label).tag($0.id) }
                                }
                                .labelsHidden().fixedSize().frame(width: 220, alignment: .leading)
                            }
                            GridRow {
                                Text("Engine")
                                Picker("Engine", selection: $state.ocr.options.engine) {
                                    Text("Automatic").tag(OcrEngineKind.auto)
                                    Text("Apple Vision").tag(OcrEngineKind.ocrs)
                                    Text("Tesseract").tag(OcrEngineKind.tesseract)
                                }
                                .onChange(of: state.ocr.options.engine) { _, engine in VisionOCR.fitLanguage(&state.ocr.options.language, to: engine) }
                                .labelsHidden().fixedSize().frame(width: 220, alignment: .leading)
                            }
                            GridRow {
                                Text("Combine engines")
                                Picker("Combine engines", selection: $state.ocr.options.strategy) {
                                    Text("Primary only").tag(OcrStrategyKind.primaryOnly)
                                    Text("Confidence weighted").tag(OcrStrategyKind.confidenceWeighted)
                                    Text("ROVER vote").tag(OcrStrategyKind.roverVote)
                                }
                                .labelsHidden().fixedSize().frame(width: 220, alignment: .leading)
                            }
                            GridRow {
                                Text("Output")
                                Picker("Output", selection: $state.ocr.options.editable) {
                                    Text("Searchable Image (Exact)").tag(false)
                                        .help("Adds invisible text over each word; the page image is not changed")
                                    Text("Editable text").tag(true)
                                        .help("Writes a new document of visible text; the scan is not changed")
                                }
                                .labelsHidden().fixedSize().frame(width: 220, alignment: .leading)
                            }
                            GridRow {
                                Text("Downsample to")
                                Picker("Downsample to", selection: $state.ocr.options.dpi) {
                                    ForEach([UInt32(600), 300, 150, 72], id: \.self) { Text("\($0) dpi").tag($0) }
                                }
                                .labelsHidden().fixedSize().frame(width: 220, alignment: .leading)
                            }
                        }
                        Toggle("Also recognize pages that already have text", isOn: $state.ocr.options.textPages)
                            .help("Pictures on those pages are recognized too; words already in the page’s text are not added again")
                        Toggle("Straighten pages scanned sideways or upside down", isOn: $state.ocr.options.autoRotate)
                        Toggle("Straighten skewed text lines", isOn: $state.ocr.options.deskew)
                        Toggle("Remove scan speckle", isOn: $state.ocr.options.denoise)
                        Toggle("Black and white (binarize)", isOn: $state.ocr.options.binarize)
                    }
                    CPGroup(title: String(localized: "Skip")) {
                        Toggle("Skip pages that already have text", isOn: $state.ocr.options.skipTextPages)
                            .help("Pages with renderable text are left alone and reported as skipped")
                        Toggle("Skip files that already have text", isOn: $state.ocr.options.skipTextFiles)
                            .help("In multiple files: a file with any text is its own skipped bucket, and nothing is written for it")
                        Toggle("Force OCR (override skip options)", isOn: $state.ocr.options.forceOcr)
                            .help("Reads pages and files even where the skip options would leave them alone")
                    }
                    CPGroup(title: String(localized: "Output folder")) {
                        HStack {
                            if let folder = state.ocr.outputFolder {
                                Text(folder).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                                    .help("The searchable copies are written here under the source names")
                                Button("Clear") { CP.state.ocr.outputFolder = nil }.controlSize(.small)
                            } else {
                                Text("Automatic").help("A folder is asked for when a multiple-file run starts")
                            }
                        }
                    }
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            }
            .frame(height: why == nil ? 620 : 580)
            if let why {
                CPNote(text: why)
                    .padding(.horizontal, DialogMetrics.inset)
                    .padding(.vertical, 10)
            }
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Recognize text"), primaryEnabled: why == nil,
                          cancel: { dismiss() }, primary: { start(); dismiss() })
        }
        .onDisappear { CP.state.ocr.save() }
    }

    private func start() {
        OCR.start(model: model)
    }
}

/// Pages: All pages / Current page / From [a] to [b] (OCR and Enhance Scanned File).
struct OcrPagesGroup: View {
    @Binding var choice: OcrPagesChoice
    @Binding var from: Int
    @Binding var to: Int
    let count: Int

    var body: some View {
        CPGroup(title: String(localized: "Pages")) {
            Picker("Pages", selection: $choice) {
                Text("All pages").tag(OcrPagesChoice.all)
                Text("Current page").tag(OcrPagesChoice.current)
                HStack(spacing: 6) {
                    Text("From")
                    ProtectPageNumberField(value: $from, max: count, isEnabled: choice == .range, label: String(localized: "From page"))
                    Text("to")
                    ProtectPageNumberField(value: $to, max: count, isEnabled: choice == .range, label: String(localized: "To page"))
                }
                .tag(OcrPagesChoice.range)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
    }
}

@MainActor
enum OCR {
    /// Recognize the dialog's pages in the background.
    static func start(model: AppModel) {
        guard let tab = model.activeTab else { return }
        let state = CP.state
        if state.isRunning(.ocr) { return model.toast(String(localized: "Text recognition is already running")) }
        var d = state.ocr
        d.to = min(max(d.to, 1), tab.pageCount)
        d.from = min(max(d.from, 1), d.to)
        state.ocr = d
        state.ocr.save()
        do {
            let job = try model.engine.startOcr(document: tab.id, pages: d.pageList(current: tab.currentPage), options: d.options)
            state.track(job, kind: .ocr, engine: model.engine) { status in finish(job, status: status, model: model) }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    private static func finish(_ job: UInt64, status: JobStatus, model: AppModel) {
        do {
            let outcome = try model.engine.finishOcr(jobId: job)
            if let summary = outcome.summary, let tab = model.tabs.first(where: { $0.id == summary.id }) {
                tab.update(summary)
                model.refreshCommands()
            }
            if outcome.review {
                if let old = CP.state.review { model.engine.ocrReviewClose(review: old.id) }
                CP.state.review = try OcrReviewModel.open(job: job, document: model.activeTab?.id ?? 0, engine: model.engine)
                OcrVerify.open(model)
            }
            model.toast(outcome.message)
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    /// Recognize text in multiple files: pick the files, then (unless remembered) the folder.
    static func batch(model: AppModel) {
        let files = CP.filesPanel(message: String(localized: "Recognize text in multiple files"))
        guard !files.isEmpty else { return }
        let state = CP.state
        if state.isRunning(.ocrBatch) { return model.toast(String(localized: "Text recognition is already running")) }
        var folder = state.ocr.outputFolder
        if folder == nil {
            guard let picked = CP.folderPanel(message: String(localized: "Choose a folder for the searchable files")) else { return }
            folder = picked.path
            state.ocr.outputFolder = picked.path
            state.ocr.save()
        }
        guard let folder else { return }
        do {
            let job = try startOcrBatch(paths: files.map(\.path), options: state.ocr.options, folder: folder)
            model.toast(String(localized: "Recognizing text… file 1 of \(files.count)"))
            state.track(job, kind: .ocrBatch, engine: model.engine) { status in
                if let message = status.message { model.toast(message) }
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}

/// Enhance Scanned File (upstream `workflows/scan_clean_ui.rs`).
struct EnhanceScanSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        let pages = max(model.activeTab?.pageCount ?? 1, 1)
        let d = state.scanClean
        let ready = d.level > 0 || d.edgeShadows || d.despeckle
        DialogScaffold(symbol: "camera.filters", title: String(localized: "Enhance scanned file"),
                       subtitle: String(localized: "Cleans up scanned pictures in place. Recognized text, comments and links stay as they are."), width: 520) {
            VStack(alignment: .leading, spacing: 12) {
                OcrPagesGroup(choice: $state.scanClean.pages, from: $state.scanClean.from, to: $state.scanClean.to, count: pages)
                CPGroup(title: String(localized: "Filters")) {
                    HStack {
                        Text("Background removal")
                        SliderField(title: String(localized: "Background removal"), value: $state.scanClean.level, range: 0...100, step: 1)
                            .frame(width: 284)
                            .help("Evens out the paper so a grey or yellowed background turns white, and darkens faint strokes. 0 is off.")
                    }
                    Toggle("Edge shadow removal", isOn: $state.scanClean.edgeShadows)
                        .help("Lightens shadows along the edges of the scan, such as a book’s gutter or a copier’s dark border")
                    Toggle("Despeckle", isOn: $state.scanClean.despeckle)
                        .help("Removes isolated dark specks such as dust and scanner noise. The only filter black and white scans take.")
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Enhance"), primaryEnabled: ready, cancel: { dismiss() }, primary: { start(); dismiss() })
        }
    }

    private func start() {
        guard let tab = model.activeTab else { return }
        let state = CP.state
        if state.isRunning(.scanClean) { return model.toast(String(localized: "Scanned pages are already being enhanced")) }
        if state.isRunning(.optimize) { return model.toast(String(localized: "Optimization is already running")) }
        let d = state.scanClean
        let to = min(max(d.to, 1), tab.pageCount)
        let from = min(max(d.from, 1), to)
        let pages: [UInt32] = switch d.pages {
        case .all: []
        case .current: [UInt32(tab.currentPage)]
        case .range: (from...to).map { UInt32($0 - 1) }
        }
        do {
            let job = try model.engine.startScanClean(document: tab.id, pages: pages, level: UInt8(d.level), edgeShadows: d.edgeShadows, despeckle: d.despeckle)
            state.track(job, kind: .scanClean, engine: model.engine) { _ in
                do {
                    let outcome = try model.engine.finishScanClean(jobId: job)
                    if let summary = outcome.summary { CP.update(model, document: summary.id, summary) }
                    model.toast(outcome.message)
                } catch {
                    model.toast(error.bridgeMessage)
                }
            }
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}

/// Shows the running job's progress card at the bottom centre of the document area, 28 pt up
/// (upstream `widgets::progress_notice`). It draws nothing else, so clicks pass through.
struct JobProgressOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var areaWidth: CGFloat = 800

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Like the toasts: the card slides up; in place under Reduce Motion.
            Group {
                if let job = CP.state.cardJob {
                    JobProgressCard(job: job, areaWidth: areaWidth)
                        .transition(Motion.glassSlide(from: .bottom, reduceMotion: reduceMotion))
                }
            }
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.presenting(reduceMotion), value: CP.state.cardJob?.id)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { areaWidth = $0 }
        .allowsHitTesting(CP.state.cardJob != nil)
    }
}

/// The progress card for optimize, scan clean-up, OCR and export (upstream `ProgressNotice`):
/// the stage on the left, the percentage on the right, a 6 pt bar and Cancel while the job can
/// be cancelled. 340 pt wide (less in a narrow area), on glass like the toasts.
struct JobProgressCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let job: ConvertProtectState.RunningJob
    var areaWidth: CGFloat = 800

    /// The card's content width (upstream: 340, at most the area less 64, at least 160).
    static func width(area: CGFloat) -> CGFloat { max(min(340, area - 64), 160) }

    /// Cancel shows while the job can still be cancelled (exports run to the end).
    static func cancellable(_ job: ConvertProtectState.RunningJob) -> Bool { !job.status.cancelling && job.kind != .export }

    /// The fraction shown, clamped to 0…1 (non-finite counts as 0).
    static func clamped(_ fraction: Float) -> Double {
        fraction.isFinite ? Double(min(max(fraction, 0), 1)) : 0
    }

    /// The percentage beside the label ("42%").
    static func percent(_ fraction: Float) -> String { "\(Int((clamped(fraction) * 100).rounded()))%" }

    var body: some View {
        let fraction = Self.clamped(job.status.fraction)
        let label = job.status.label.isEmpty ? String(localized: "Working…") : job.status.label
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label)
                    .font(Typography.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(label)
                Spacer(minLength: 8)
                Text(Self.percent(job.status.fraction))
                    .font(Typography.secondaryMedium)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .animation(Motion.respecting(reduceMotion, Motion.progress), value: fraction)
                .accessibilityLabel(Text(label))
            if Self.cancellable(job) {
                HStack {
                    Spacer(minLength: 0)
                    Button("Cancel") { CP.state.cancel(job.id, engine: model.engine) }
                        .buttonStyle(.pill)
                        .controlSize(.small)
                }
            }
        }
        .frame(width: Self.width(area: areaWidth))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .floating(in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
