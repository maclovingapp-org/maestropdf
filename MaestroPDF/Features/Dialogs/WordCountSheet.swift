import Synchronization
import SwiftUI

/// The running count's progress: the engine reports the pages read and asks whether to go on.
/// Cancelling stops the engine at the next page (upstream cancels a count whose document, page
/// or exclusions changed, or whose dialog closed).
final class WordCountJob: WordCountProgress, Sendable {
    private let state = Mutex<(read: UInt32, cancelled: Bool)>((0, false))
    private let onProgress: @Sendable (UInt32) -> Void

    init(onProgress: @escaping @Sendable (UInt32) -> Void = { _ in }) {
        self.onProgress = onProgress
    }

    var pagesRead: UInt32 { state.withLock { $0.read } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    func cancel() { state.withLock { $0.cancelled = true } }

    func pagesRead(pages: UInt32) -> Bool {
        let go = state.withLock { s -> Bool in
            s.read = pages
            return !s.cancelled
        }
        if go { onProgress(pages) }
        return go
    }
}

/// The spinner's "{n} pages read", from the running job only (a replaced job's late reports
/// are ignored).
@MainActor
@Observable
final class WordCountProgressModel {
    private(set) var pagesRead: UInt32 = 0
    private var job: WordCountJob?

    func start(_ job: WordCountJob) {
        self.job = job
        pagesRead = 0
    }

    func report(_ n: UInt32) {
        guard let job, !job.isCancelled else { return }
        pagesRead = job.pagesRead
    }
}

/// Word count (upstream `word_count_ui`): counted off the main thread, again whenever the
/// document, the current page or the exclusions change; a stale count is never shown.
struct WordCountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var currentPageOnly = false
    @State private var excludeTables = false
    @State private var excludeCode = false
    @State private var excludeImages = false
    @State private var result: Result<WordCountReport, Error>?
    @State private var blocked: String?
    @State private var progress = WordCountProgressModel()

    private struct Key: Equatable {
        let document: UInt64
        let revision: Int
        let page: Int?
        let tables: Bool, code: Bool, images: Bool
    }

    private var key: Key? {
        guard let t = model.activeTab else { return nil }
        return Key(document: t.id, revision: t.revision, page: currentPageOnly ? t.currentPage : nil, tables: excludeTables, code: excludeCode, images: excludeImages)
    }

    var body: some View {
        DialogScaffold(symbol: "character.cursor.ibeam", title: String(localized: "Word count"),
                       subtitle: String(localized: "Counts the words and characters in this document."), width: 440) {
            VStack(alignment: .leading, spacing: 10) {
                if let blocked {
                    Text(blocked).font(Typography.body).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Toggle("Current page only", isOn: $currentPageOnly)
                    Divider()
                    Toggle("Exclude tagged tables", isOn: $excludeTables)
                    Toggle("Exclude tagged code blocks", isOn: $excludeCode)
                    Toggle("Exclude image/OCR text", isOn: $excludeImages)
                    Text("Exclusions use PDF tags. Untagged tables and code remain included. Image exclusion also removes invisible text.")
                        .font(Typography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    results
                }
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(showsCancel: false, primaryTitle: String(localized: "Close"), cancel: { dismiss() }, primary: { dismiss() })
        }
        .task(id: key) { await count() }
    }

    @ViewBuilder private var results: some View {
        switch result {
        case .success(let report):
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                row(String(localized: "Words"), report.words)
                row(String(localized: "Characters"), report.characters)
                row(String(localized: "Characters without spaces"), report.charactersWithoutSpaces)
                row(String(localized: "Pages counted"), UInt64(report.pagesCounted))
            }
            if report.pagesWithoutText > 0 {
                Text("Some pages contain no countable text. Scanned images need OCR first.").font(Typography.secondary).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if report.unclassifiedStructure {
                Text("Some content could not be classified safely and was kept in the count.").font(Typography.secondary).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .failure(let error):
            Text(error.localizedDescription).foregroundStyle(Palette.danger)
        case nil:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Counting words… \(progress.pagesRead) pages read").foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private func row(_ label: String, _ value: UInt64) -> some View {
        GridRow {
            Text(label)
            Text(value.formatted()).fontWeight(.semibold).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }

    private func count() async {
        guard let key else { return }
        blocked = (try? model.engine.wordCountBlocked(document: key.document)) ?? nil
        guard blocked == nil else { return }
        result = nil
        let engine = model.engine
        let page = key.page.map { UInt32($0) }
        let shown = progress
        let job = WordCountJob { n in Task { @MainActor in shown.report(n) } }
        shown.start(job)
        let outcome = await withTaskCancellationHandler {
            await Task.detached { () -> Result<WordCountReport, Error> in
                Result { try engine.wordCountWithProgress(document: key.document, page: page, excludeTables: key.tables, excludeCode: key.code, excludeImages: key.images, progress: job) }
            }.value
        } onCancel: {
            job.cancel()
        }
        // A count that was replaced (new document state, page or exclusions) or closed is never shown.
        guard !Task.isCancelled, !job.isCancelled else { return }
        result = outcome
    }
}
