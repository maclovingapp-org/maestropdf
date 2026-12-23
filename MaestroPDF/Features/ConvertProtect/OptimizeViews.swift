import SwiftUI

/// The PDF Optimizer (upstream `workflows/optimize_ui.rs`): Settings preset and Compatibility,
/// then the Images, Discard Objects, Discard User Data and Clean Up panels.
struct OptimizeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = CP.state
        DialogScaffold(symbol: "gauge.with.dots.needle.50percent", title: String(localized: "PDF optimizer"),
                       subtitle: String(localized: "Chooses how images and content are compressed or removed, then saves an optimized copy."), width: 640) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Settings")
                    Picker("Settings", selection: preset) {
                        Text("Standard").tag("standard")
                        Text("Mobile").tag("mobile")
                        Text("Maximum").tag("maximum")
                        if optimizePresetOf(options: state.optimize) == nil { Text("Custom").tag("custom") }
                    }
                    .labelsHidden().fixedSize()
                    Spacer().frame(width: 8)
                    Text("Compatibility")
                    Picker("Compatibility", selection: $state.optimize.compatibility) {
                        ForEach(optimizeCompatibilities(), id: \.self) { c in
                            Text(c == "retain" ? String(localized: "Retain existing") : "PDF \(c)").tag(c)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                Picker("Panel", selection: $state.optimizeTab) {
                    ForEach(OptimizeTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Divider()
                Group {
                    switch state.optimizeTab {
                    case .images: imagesPanel
                    case .discardObjects: discardObjects
                    case .discardUserData: discardUserData
                    case .cleanUp: cleanUp
                    }
                }
                .frame(minHeight: 300, alignment: .topLeading)
                Divider()
                // A real optimization of the document with these settings (sampled for large files).
                HStack(spacing: 8) {
                    Button("Estimate Size") { Task { await estimateSize() } }
                        .disabled(estimating)
                    if estimating {
                        ProgressView().controlSize(.small)
                    } else if let estimate {
                        Text("\(ByteCountFormatter.file(estimate.originalBytes)) → \(estimate.exact ? "" : String(localized: "about "))\(ByteCountFormatter.file(estimate.estimatedBytes))")
                            .font(Typography.body).monospacedDigit()
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            Button("Audit space usage…") { model.activeDialog = CPDialog.audit }
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { dismiss() }, primary: run)
        }
        .onChange(of: CP.state.optimize) { _, _ in estimate = nil }
    }

    @State private var estimate: SizeEstimate?
    @State private var estimating = false

    private func estimateSize() async {
        guard let tab = model.activeTab else { return }
        estimating = true
        let engine = model.engine
        let id = tab.id
        let options = CP.state.optimize
        estimate = await Task.detached { try? engine.estimateOptimizedSize(document: id, options: options, reduce: false) }.value
        estimating = false
    }

    private var preset: Binding<String> {
        Binding(get: { optimizePresetOf(options: CP.state.optimize) ?? "custom" }, set: { name in
            guard name != "custom" else { return }
            let discard = CP.state.optimize.discard
            CP.state.optimize = optimizePreset(name: name)
            CP.state.optimize.discard = discard
        })
    }

    @ViewBuilder private var imagesPanel: some View {
        @Bindable var state = CP.state
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Merge image fragments", isOn: $state.optimize.mergeFragments)
            ImageRow(title: String(localized: "Color Images"), options: $state.optimize.color)
            ImageRow(title: String(localized: "Grayscale Images"), options: $state.optimize.gray)
            MonoRow(options: $state.optimize.mono)
            CPNote(text: String(localized: "Each image is measured where pages draw it; an image is replaced only if the result is smaller."))
        }
    }

    @ViewBuilder private var discardObjects: some View {
        @Bindable var state = CP.state
        VStack(alignment: .leading, spacing: 8) {
            discard("links-actions-scripts", String(localized: "Discard all links, actions and JavaScript"))
            Toggle("Discard alternate images", isOn: $state.optimize.discardAlternateImages)
            Toggle("Discard embedded page thumbnails", isOn: $state.optimize.discardThumbnails)
            Toggle("Discard document tags", isOn: $state.optimize.discardTags)
            Toggle("Discard embedded print settings", isOn: $state.optimize.discardPrintSettings)
            discard("bookmarks", String(localized: "Discard bookmarks"))
            discard("form-fields", String(localized: "Flatten form fields"))
            discard("hidden-layers", String(localized: "Discard hidden layer content"))
        }
    }

    @ViewBuilder private var discardUserData: some View {
        VStack(alignment: .leading, spacing: 8) {
            discard("comments", String(localized: "Discard all comments, forms and multimedia"))
            discard("metadata", String(localized: "Discard document information and metadata"))
            discard("attachments", String(localized: "Discard all object data (file attachments)"))
            discard("private-data", String(localized: "Discard private data of other applications"))
            discard("hidden-text", String(localized: "Discard hidden text"))
        }
    }

    @ViewBuilder private var cleanUp: some View {
        @Bindable var state = CP.state
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Use Flate to encode streams that are not encoded", isOn: $state.optimize.flateUnencoded)
            Toggle("In streams that use LZW encoding, use Flate instead", isOn: $state.optimize.lzwToFlate)
            Toggle("Remove invalid links and bookmarks", isOn: $state.optimize.removeInvalidLinks)
            Toggle("Remove unreferenced named destinations", isOn: $state.optimize.removeUnreferencedDests)
            Toggle("Compress document structure (object streams)", isOn: Binding(
                get: { optimizeEffectiveObjectStreams(options: CP.state.optimize) },
                set: { CP.state.optimize.objectStreams = $0 }))
                .disabled(state.optimize.compatibility == "1.4")
            Toggle("Remove unused objects and merge identical ones", isOn: .constant(true)).disabled(true)
        }
    }

    /// A Remove Hidden Information category the optimizer discards.
    private func discard(_ id: String, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { CP.state.optimize.discard.contains(id) }, set: { on in
            CP.state.optimize.discard.removeAll { $0 == id }
            if on { CP.state.optimize.discard.append(id) }
        }))
    }

    private func run() {
        dismiss()
        Optimize.start(model: model, reduce: false)
    }
}

private struct ImageRow: View {
    let title: String
    @Binding var options: ImageOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Typography.bodyEmphasis)
            HStack(spacing: 6) {
                Toggle("Bicubic downsampling to", isOn: $options.downsample)
                PpiField(value: $options.targetPpi, enabled: options.downsample, label: String(localized: "Downsample to"))
                Text("for images above")
                PpiField(value: Binding(get: { options.abovePpi }, set: { options.abovePpi = max($0, options.targetPpi) }), enabled: options.downsample,
                         label: String(localized: "For images above"))
            }
            HStack(spacing: 6) {
                Text("Compression")
                Picker("Compression", selection: $options.compression) {
                    Text("JPEG").tag(ImageCompressionKind.jpeg)
                    Text("ZIP").tag(ImageCompressionKind.zip)
                    Text("Retain existing").tag(ImageCompressionKind.retain)
                }
                .labelsHidden().fixedSize()
                if options.compression == .jpeg {
                    Text("Quality")
                    Picker("Quality", selection: quality) {
                        ForEach(optimizeQualities(), id: \.value) { q in Text(LocalizedStringKey(q.name)).tag(q.value) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    /// The nearest named quality step.
    private var quality: Binding<UInt8> {
        Binding(get: {
            optimizeQualities().min { abs(Int($0.value) - Int(options.quality)) < abs(Int($1.value) - Int(options.quality)) }?.value ?? 60
        }, set: { options.quality = $0 })
    }
}

private struct MonoRow: View {
    @Binding var options: MonoOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Monochrome Images").font(Typography.bodyEmphasis)
            HStack(spacing: 6) {
                Toggle("Downsample to", isOn: $options.downsample)
                PpiField(value: $options.targetPpi, enabled: options.downsample, label: String(localized: "Downsample to"))
                Text("for images above")
                PpiField(value: Binding(get: { options.abovePpi }, set: { options.abovePpi = max($0, options.targetPpi) }), enabled: options.downsample,
                         label: String(localized: "For images above"))
            }
            HStack(spacing: 6) {
                Text("Compression")
                Picker("Compression", selection: $options.compression) {
                    Text("Smallest lossless (JBIG2 or Group 4)").tag(MonoCompressionKind.jbig2Lossless)
                    Text("CCITT Group 4").tag(MonoCompressionKind.ccittG4)
                    Text("JBIG2 (lossless)").tag(MonoCompressionKind.jbig2)
                    Text("Retain existing").tag(MonoCompressionKind.retain)
                }
                .labelsHidden().fixedSize()
            }
        }
    }
}

/// A resolution field, 9–2400 ppi.
private struct PpiField: View {
    @Binding var value: Double
    let enabled: Bool
    let label: String

    var body: some View {
        HStack(spacing: 3) {
            TextField(label, value: Binding(get: { value }, set: { value = min(max($0, 9), 2400) }), format: .number.precision(.fractionLength(0)))
                .labelsHidden()
                .textFieldStyle(.soft)
                .multilineTextAlignment(.trailing)
                .frame(width: 58)
                .accessibilityLabel(label)
            Text("ppi").foregroundStyle(.secondary)
        }
        .disabled(!enabled)
    }
}

/// Audit Space Usage: how the file's bytes are spent, by kind of content. OK returns to the
/// Optimizer.
struct SpaceAuditSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let rows = model.activeTab.flatMap { try? model.engine.spaceAudit(document: $0.id) } ?? []
        let total = rows.reduce(UInt64(0)) { $0 + $1.bytes }
        DialogScaffold(symbol: "chart.pie", title: String(localized: "Space audit"),
                       subtitle: String(localized: "What takes up the space in this file, by kind of content."), width: 520) {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    GridRow {
                        Text("Description").foregroundStyle(.secondary)
                        Text("Bytes").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text("Percentage").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    }
                    Divider().gridCellColumns(3)
                    ForEach(rows.indices, id: \.self) { i in
                        GridRow {
                            Text(LocalizedStringKey(rows[i].label))
                            Text("\(rows[i].bytes)").monospacedDigit()
                            Text(String(format: "%.2f%%", rows[i].percent)).monospacedDigit()
                        }
                    }
                    Divider().gridCellColumns(3)
                    GridRow {
                        Text("Total").bold()
                        Text("\(total)").monospacedDigit().bold()
                        Text("100.00%").monospacedDigit().bold()
                    }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "OK"), cancel: { model.activeDialog = CPDialog.optimize },
                          primary: { model.activeDialog = CPDialog.optimize })
        }
    }
}

@MainActor
enum Optimize {
    /// Reduce File Size (`reduce`) or the Optimizer's choices, in the background; the copy is
    /// saved once it is done.
    static func start(model: AppModel, reduce: Bool) {
        guard let tab = model.activeTab else { return }
        let state = CP.state
        if state.isRunning(.optimize) { return model.toast(String(localized: "Optimization is already running")) }
        if state.isRunning(.scanClean) { return model.toast(String(localized: "Scanned pages are already being enhanced")) }
        do {
            let job = try model.engine.startOptimize(document: tab.id, options: state.optimize, reduce: reduce)
            state.track(job, kind: .optimize, engine: model.engine) { _ in finish(job, model: model) }
        } catch {
            model.toast(String(localized: "Couldn’t optimize the file: \(error.bridgeMessage)"))
        }
    }

    private static func finish(_ job: UInt64, model: AppModel) {
        do {
            let outcome = try model.engine.optimizeOutcome(jobId: job)
            guard outcome.save else {
                model.engine.forgetJob(jobId: job)
                if let message = outcome.message { model.toast(message) }
                return
            }
            let folder = outcome.folder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            guard let url = CP.savePanel(name: outcome.suggestedName, types: [.pdf], folder: folder) else {
                model.engine.forgetJob(jobId: job)
                return
            }
            model.toast(try model.engine.saveOptimized(jobId: job, path: url.path))
        } catch {
            model.toast(error.bridgeMessage)
        }
    }
}
