import AppKit
import SwiftUI

/// Reduce File Size: best quality for the size, or smaller than a target, with an estimate before
/// it runs and a before/after review (sizes and a page side by side) before the copy is saved.
@MainActor
@Observable
final class ReduceState {
    static let shared = ReduceState()

    enum Goal: Hashable { case best, target }
    var goal: Goal = .best
    /// The target in megabytes.
    var targetMB: Double = 10
    var estimate: SizeEstimate?
    var estimating = false
    /// The finished copy, waiting for Save or Discard.
    var result: Result?

    struct Result {
        let document: UInt64
        let tempURL: URL
        let suggestedName: String
        let folder: URL?
        let originalBytes: UInt64
        let reducedBytes: UInt64
        /// For a target: whether it was reached.
        var reached = true
        var note: String?
    }

    var targetBytes: UInt64 { UInt64(max(targetMB, 0.05) * 1_000_000) }
}

struct ReduceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable private var state = ReduceState.shared

    var body: some View {
        let size = currentSize
        DialogScaffold(symbol: "arrow.down.right.and.arrow.up.left", title: String(localized: "Reduce file size"),
                       subtitle: String(localized: "Makes a smaller copy of this document for you to review before saving."), width: 480) {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Goal", selection: $state.goal) {
                    Text("Best quality for the size").tag(ReduceState.Goal.best)
                    Text("Smaller than a size").tag(ReduceState.Goal.target)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                // The size, on its own row so the keyboard and VoiceOver reach it.
                HStack(spacing: 6) {
                    Text("Size")
                    TextField("Target size in megabytes", value: $state.targetMB, format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.soft)
                    Text("MB")
                }
                .padding(.leading, 20)
                .disabled(state.goal != .target)
                Divider()
                HStack(spacing: 6) {
                    Text("Now").foregroundStyle(.secondary)
                    Text(size.map(ByteCountFormatter.file) ?? "—").monospacedDigit()
                    Spacer()
                    if state.goal == .best {
                        if state.estimating {
                            ProgressView().controlSize(.small)
                            Text("Estimating…").foregroundStyle(.secondary)
                        } else if let e = state.estimate {
                            Text(e.exact ? "After" : "About").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.file(e.estimatedBytes)).monospacedDigit()
                        }
                    } else {
                        Text("After").foregroundStyle(.secondary)
                        Text("under \(ByteCountFormatter.file(state.targetBytes))").monospacedDigit()
                    }
                }
                .font(Typography.body)
                CPNote(text: state.goal == .best
                       ? String(localized: "Pictures are resampled and recompressed, scans split into sharp text and a light background, and duplicates removed. The original file is not changed.")
                       : String(localized: "Picture quality and resolution are lowered step by step until the copy fits. Text and drawings stay sharp. The original file is not changed."))
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Reduce"), cancel: { dismiss() }, primary: { dismiss(); Optimize.reduce(model: model) })
        }
        .task(id: model.activeTab?.id) { await estimate() }
    }

    private var currentSize: UInt64? {
        guard let url = model.activeTab?.url,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return UInt64(size)
    }

    private func estimate() async {
        guard let tab = model.activeTab else { return }
        state.estimating = true
        state.estimate = nil
        let engine = model.engine
        let id = tab.id
        let options = CP.state.optimize
        let result = await Task.detached { try? engine.estimateOptimizedSize(document: id, options: options, reduce: true) }.value
        state.estimate = result
        state.estimating = false
    }
}

/// The finished copy: sizes, a page of the original and the copy side by side, Save or Discard.
struct ReduceResultSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable private var state = ReduceState.shared
    @State private var page = 0
    @State private var before: NSImage?
    @State private var after: NSImage?

    var body: some View {
        if let result = state.result {
            let pages = max(model.tab(result.document)?.pageCount ?? 1, 1)
            DialogScaffold(symbol: "arrow.down.right.and.arrow.up.left", title: String(localized: "Reduced copy"),
                           subtitle: String(localized: "Compare the copy with the original, then save it or discard it."), width: 640) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Text(ByteCountFormatter.file(result.originalBytes)).monospacedDigit()
                        Image(icon: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(ByteCountFormatter.file(result.reducedBytes)).monospacedDigit().fontWeight(.semibold)
                        if result.originalBytes > 0 {
                            let saved = 100 - Int((Double(result.reducedBytes) / Double(result.originalBytes) * 100).rounded())
                            Text(saved > 0 ? String(localized: "(\(saved)% smaller)") : String(localized: "(no smaller)"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(Typography.body)
                    .accessibilityElement(children: .combine)
                    if let note = result.note { CPNote(text: note) }
                    HStack(alignment: .top, spacing: 12) {
                        preview(before, caption: String(localized: "Original"))
                        preview(after, caption: String(localized: "Reduced"))
                    }
                    HStack {
                        Spacer()
                        Button { page = max(page - 1, 0) } label: { Image(icon: "chevron.left") }
                            .disabled(page == 0).help("Previous page").accessibilityLabel(Text("Previous page"))
                        Text("Page \(page + 1) of \(pages)").monospacedDigit().font(Typography.secondary)
                        Button { page = min(page + 1, pages - 1) } label: { Image(icon: "chevron.right") }
                            .disabled(page >= pages - 1).help("Next page").accessibilityLabel(Text("Next page"))
                        Spacer()
                    }
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            } footer: {
                DialogButtons(cancelTitle: String(localized: "Discard"), primaryTitle: String(localized: "Save…"),
                              cancel: { dismiss(); Optimize.discardReduced() },
                              primary: { dismiss(); Optimize.saveReduced(model: model) })
            }
            .task(id: page) { await render(result) }
        }
    }

    private func preview(_ image: NSImage?, caption: String) -> some View {
        VStack(spacing: 6) {
            ZStack {
                Rectangle().fill(Palette.pasteboard)
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 360)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            Text(caption).font(Typography.secondary).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(caption), page \(page + 1)"))
    }

    /// Both pages through the engine (the same renderer as the canvas), at a preview resolution.
    private func render(_ result: ReduceState.Result) async {
        before = nil
        after = nil
        let engine = model.engine
        let pageText = "\(page + 1)"
        let original = try? engine.documentBytes(document: result.document)
        let reduced = try? Data(contentsOf: result.tempURL)
        let images = await Task.detached { () -> (Data?, Data?) in
            func one(_ bytes: Data?) -> Data? {
                guard let bytes else { return nil }
                return (try? shortcutPageImages(file: ShortcutFile(name: "p.pdf", bytes: bytes), dpi: 110, jpeg: false, pages: pageText))?.first?.bytes
            }
            return (one(original), one(reduced))
        }.value
        before = images.0.flatMap(NSImage.init(data:))
        after = images.1.flatMap(NSImage.init(data:))
    }
}

extension ByteCountFormatter {
    static func file(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

extension Optimize {
    /// Reduce File Size with the sheet's goal; the copy goes to the review sheet.
    static func reduce(model: AppModel) {
        guard let tab = model.activeTab else { return }
        let state = CP.state
        if state.isRunning(.optimize) { return model.toast(String(localized: "Optimization is already running")) }
        let reduceState = ReduceState.shared
        do {
            if reduceState.goal == .target {
                let job = try model.engine.startTargetSize(document: tab.id, options: state.optimize, targetBytes: reduceState.targetBytes)
                state.track(job, kind: .optimize, engine: model.engine) { _ in finishTarget(job, document: tab.id, model: model) }
            } else {
                let job = try model.engine.startOptimize(document: tab.id, options: state.optimize, reduce: true)
                state.track(job, kind: .optimize, engine: model.engine) { _ in finishReduce(job, document: tab.id, model: model) }
            }
        } catch {
            model.toast(String(localized: "Couldn’t reduce the file: \(error.bridgeMessage)"))
        }
    }

    private static func finishReduce(_ job: UInt64, document: UInt64, model: AppModel) {
        do {
            let outcome = try model.engine.optimizeOutcome(jobId: job)
            guard outcome.save else {
                model.engine.forgetJob(jobId: job)
                if let message = outcome.message { model.toast(message) }
                return
            }
            review(job, document: document, name: outcome.suggestedName, folder: outcome.folder, reached: true, note: nil, model: model)
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    private static func finishTarget(_ job: UInt64, document: UInt64, model: AppModel) {
        do {
            let outcome = try model.engine.targetSizeOutcome(jobId: job)
            guard outcome.save else {
                model.engine.forgetJob(jobId: job)
                if let message = outcome.message { model.toast(message) }
                return
            }
            let note = outcome.reached
                ? String(localized: "Pictures at about \(outcome.imagePpi) ppi, JPEG quality \(outcome.jpegQuality).")
                : String(localized: "The file can’t be made smaller than \(ByteCountFormatter.file(outcome.targetBytes)) without losing too much; this is the smallest copy.")
            review(job, document: document, name: outcome.suggestedName, folder: outcome.folder, reached: outcome.reached, note: note, model: model)
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    /// Write the copy to a private temporary file and open the review sheet.
    private static func review(_ job: UInt64, document: UInt64, name: String, folder: String?, reached: Bool, note: String?, model: AppModel) {
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Reduced", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let temp = dir.appendingPathComponent(name)
            _ = try model.engine.saveOptimized(jobId: job, path: temp.path)
            let original = (try? model.engine.documentBytes(document: document).count).map(UInt64.init) ?? 0
            let reduced = UInt64((try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            ReduceState.shared.result = ReduceState.Result(
                document: document, tempURL: temp, suggestedName: name, folder: folder.map { URL(fileURLWithPath: $0, isDirectory: true) },
                originalBytes: original, reducedBytes: reduced, reached: reached, note: note)
            model.activeDialog = CPDialog.reduceResult
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    static func saveReduced(model: AppModel) {
        guard let result = ReduceState.shared.result else { return }
        defer { discardReduced() }
        guard let url = CP.savePanel(name: result.suggestedName, types: [.pdf], folder: result.folder) else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: result.tempURL) }
            else { try FileManager.default.copyItem(at: result.tempURL, to: url) }
            model.toast(String(localized: "\(ByteCountFormatter.file(result.originalBytes)) → \(ByteCountFormatter.file(result.reducedBytes))"),
                        title: String(localized: "Saved \(url.lastPathComponent)"), kind: .status, actions: model.fileActions(url))
        } catch {
            model.toast(String(localized: "Couldn’t save \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }

    static func discardReduced() {
        if let url = ReduceState.shared.result?.tempURL { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        ReduceState.shared.result = nil
    }
}
