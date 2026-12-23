import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The Convert & Protect area's state: dialog drafts, the Redact and camera tools, and the
/// background jobs (export, optimize, OCR, scan clean-up, actions) with their progress.
///
/// It lives beside `AppModel` (a shared file) as one instance for the app.
@MainActor
@Observable
final class ConvertProtectState {
    static let shared = ConvertProtectState()

    // MARK: Drafts

    var protect = protectDefaults()
    /// The command to run once the permissions password is accepted (Protect, Remove security).
    var unlockThen: String?
    var exportKind: ExportKind = .image
    var export = ExportDraft()
    var optimize = optimizeDefaults()
    var optimizeTab: OptimizeTab = .images
    var redactPages = RedactPagesDraft()
    var redactSearch = RedactSearchDraft()
    var redactFound: UInt32?
    var redactPrefs = RedactPrefs.load()
    var redactBefore: RedactPrefs?
    var hidden: [HiddenRow] = []
    var ocr = OcrDraft.load()
    var scanClean = ScanCleanDraft()
    var pdfaPart: UInt8 = 2
    var pdfaIssues: [PdfaIssue]?
    var wizardSelected: String?

    /// Documents whose secured notice was turned off ("Don't show again" turns it off everywhere).
    var showSecuredNotice = AppModel.storage.object(forKey: "cp.showSecuredNotice") as? Bool ?? true {
        didSet { AppModel.storage.set(showSecuredNotice, forKey: "cp.showSecuredNotice") }
    }

    // MARK: Camera tool

    /// The quadrilateral being placed (view-space corners, 8 numbers) and its page.
    var cameraPage: Int?
    var cameraCorners: [Float] = []
    /// After Enhance page: the look and level chosen, and the state to re-enhance from.
    var cameraDone: CameraState?
    var cameraLook: CameraLook = .colour
    var cameraLevel: Double = 50

    // MARK: OCR review (Correct recognized text)

    var review: OcrReviewModel?

    // MARK: Jobs

    struct RunningJob: Identifiable {
        let id: UInt64
        let kind: JobKind
        var status: JobStatus
    }

    enum JobKind {
        case export, optimize, ocr, ocrBatch, scanClean, action

        /// Optimization and scan clean-up share the progress card; they don't run together.
        var usesCard: Bool { self == .optimize || self == .scanClean }
    }

    private(set) var jobs: [RunningJob] = []
    @ObservationIgnored private var completions: [UInt64: @MainActor (JobStatus) -> Void] = [:]
    @ObservationIgnored private var polling: Task<Void, Never>?

    func isRunning(_ kind: JobKind) -> Bool { jobs.contains { $0.kind == kind } }

    /// The job shown in the progress card, if any (optimize, scan clean-up, OCR).
    var cardJob: RunningJob? { jobs.first { $0.kind != .export && $0.kind != .action && $0.kind != .ocrBatch } ?? jobs.first }

    /// Follow a started job; `done` runs on the main actor once it has finished.
    func track(_ id: UInt64, kind: JobKind, engine: Engine, done: @escaping @MainActor (JobStatus) -> Void) {
        let status = (try? engine.jobStatus(jobId: id)) ?? JobStatus(label: "", fraction: 0, done: 0, total: 0, cancelling: false, finished: false, message: nil, failed: false)
        jobs.append(RunningJob(id: id, kind: kind, status: status))
        completions[id] = done
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while let self, !self.jobs.isEmpty, !Task.isCancelled {
                for index in self.jobs.indices.reversed() {
                    let id = self.jobs[index].id
                    guard let status = try? engine.jobStatus(jobId: id) else {
                        self.jobs.remove(at: index)
                        self.completions[id] = nil
                        continue
                    }
                    if status.finished {
                        self.jobs.remove(at: index)
                        let completion = self.completions.removeValue(forKey: id)
                        completion?(status)
                    } else {
                        self.jobs[index].status = status
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.polling = nil
        }
    }

    func cancel(_ id: UInt64, engine: Engine) {
        try? engine.cancelJob(jobId: id)
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            jobs[index].status.cancelling = true
            jobs[index].status.label = String(localized: "Cancelling…")
        }
    }
}

// MARK: - Drafts

enum OptimizeTab: String, CaseIterable, Identifiable {
    case images, discardObjects, discardUserData, cleanUp
    var id: String { rawValue }
    var title: String {
        switch self {
        case .images: String(localized: "Images")
        case .discardObjects: String(localized: "Discard Objects")
        case .discardUserData: String(localized: "Discard User Data")
        case .cleanUp: String(localized: "Clean Up")
        }
    }
}

/// Export dialog choices (upstream `ExportDraft`, defaults 150 dpi, PNG, all pages).
struct ExportDraft: Equatable {
    var dpi: Double = 150
    var range = PageRangeDraft()
    var format: ExportImageFormat = .png
    var quality: Double = 85
    var minSide: UInt32 = 0
}

enum PageSubset: String, CaseIterable, Identifiable {
    case all, even, odd
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: String(localized: "All pages in range")
        case .even: String(localized: "Even pages only")
        case .odd: String(localized: "Odd pages only")
        }
    }
}

/// upstream `marks_ui::PageRange`: all pages or from–to, with an even/odd subset.
struct PageRangeDraft: Equatable {
    var all = true
    var from = 1
    var to = Int.max
    var subset: PageSubset = .all

    /// The 0-based pages the range selects in a document of `count` pages.
    func pages(count: Int) -> [UInt32] {
        let (a, b) = all ? (1, count) : (max(from, 1), min(to, count))
        guard a <= b else { return [] }
        return (a...b).filter { p in
            switch subset {
            case .all: true
            case .even: p % 2 == 0
            case .odd: p % 2 == 1
            }
        }.map { UInt32($0 - 1) }
    }
}

struct RedactPagesDraft: Equatable {
    var current = true
    var from = 1
    var to = 1
}

struct RedactSearchDraft: Equatable {
    var mode: RedactSearchMode = .phrase
    var text = ""
    var words = ""
    var caseSensitive = false
    var wholeWords = false
    var pattern = "phone"

    var search: RedactSearch {
        RedactSearch(mode: mode, text: text, words: words, caseSensitive: caseSensitive, wholeWords: wholeWords, pattern: pattern)
    }
}

/// Redaction Tool Properties (upstream `RedactPrefs`), saved when "Make properties default" is on.
struct RedactPrefs: Codable, Equatable {
    /// `nil`: "No colour".
    var fill: [Double]? = [0, 0, 0]
    var useOverlay = false
    var overlay = ""
    var useCode = false
    var codeSet = redactionCodeSets().first?.id ?? "foia"
    var codes: [String] = []
    var font = "helvetica"
    /// 0 = auto-size.
    var size: Double = 0
    var color: [Double] = [1, 0, 0]
    var align: UInt8 = 1
    var repeatText = false
    var outline: [Double] = [0.89, 0.13, 0.13]
    var hoverFill: [Double] = [0.89, 0.13, 0.13]
    var opacity: Double = 1
    var remember = true

    var overlayText: String {
        guard useOverlay else { return "" }
        return useCode ? redactionCodeOverlay(set: codeSet, codes: codes) : overlay
    }

    var look: RedactLook {
        RedactLook(fill: fill, overlay: overlayText, font: font, size: size, color: color, align: align, repeat: repeatText,
                   outline: outline, opacity: opacity, author: Self.author)
    }

    /// Settings ▸ Comment ▸ Author, else the account's name.
    static var author: String {
        let stored = AppModel.storage.string(forKey: "author")?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? NSFullUserName() : stored
    }

    static func load() -> RedactPrefs {
        guard let data = AppModel.storage.data(forKey: "cp.redactPrefs"), let prefs = try? JSONDecoder().decode(RedactPrefs.self, from: data) else {
            return RedactPrefs()
        }
        return prefs
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { AppModel.storage.set(data, forKey: "cp.redactPrefs") }
    }
}

struct HiddenRow: Identifiable, Equatable {
    let id: String
    let label: String
    let count: UInt32
    var on: Bool
}

enum OcrPagesChoice: String, CaseIterable, Identifiable {
    case all, current, range
    var id: String { rawValue }
}

/// Recognize Text choices (upstream `OcrDraft`), remembered between runs.
struct OcrDraft: Equatable {
    var pages: OcrPagesChoice = .all
    var from = 1
    var to = 1
    var options = ocrDefaults()
    /// Multiple files: where the searchable copies go (`nil`: ask).
    var outputFolder: String?

    static func load() -> OcrDraft {
        var d = OcrDraft()
        let defaults = AppModel.storage
        if let engine = defaults.string(forKey: "cp.ocr.engine") {
            d.options.engine = engine == "auto" ? .auto : (engine == "tesseract" ? .tesseract : .ocrs)
            if d.options.engine == .auto { d.options.strategy = .confidenceWeighted }
        }
        if let lang = defaults.string(forKey: "cp.ocr.language") { d.options.language = lang }
        VisionOCR.fitLanguage(&d.options.language, to: d.options.engine)
        if let strategy = defaults.string(forKey: "cp.ocr.strategy") {
            d.options.strategy = strategy == "confidence" ? .confidenceWeighted : (strategy == "rover" ? .roverVote : .primaryOnly)
        }
        d.options.editable = defaults.string(forKey: "cp.ocr.output") == "editable"
        for (key, path) in OcrDraft.flags { if let on = defaults.object(forKey: key) as? Bool { d.options[keyPath: path] = on } }
        d.outputFolder = defaults.string(forKey: "cp.ocr.folder")
        return d
    }

    private static var flags: [(String, WritableKeyPath<OcrOptions, Bool>)] { [
        ("cp.ocr.textPages", \.textPages), ("cp.ocr.autoRotate", \.autoRotate), ("cp.ocr.deskew", \.deskew), ("cp.ocr.denoise", \.denoise), ("cp.ocr.binarize", \.binarize),
        ("cp.ocr.skipTextFiles", \.skipTextFiles), ("cp.ocr.skipTextPages", \.skipTextPages), ("cp.ocr.forceOcr", \.forceOcr),
    ] }

    func save() {
        let defaults = AppModel.storage
        defaults.set(options.language, forKey: "cp.ocr.language")
        defaults.set(options.engine == .auto ? "auto" : (options.engine == .tesseract ? "tesseract" : "ocrs"), forKey: "cp.ocr.engine")
        defaults.set(options.strategy == .confidenceWeighted ? "confidence" : (options.strategy == .roverVote ? "rover" : "primary"), forKey: "cp.ocr.strategy")
        defaults.set(options.editable ? "editable" : "searchable", forKey: "cp.ocr.output")
        for (key, path) in OcrDraft.flags { defaults.set(options[keyPath: path], forKey: key) }
        defaults.set(outputFolder, forKey: "cp.ocr.folder")
    }

    /// The 0-based pages to read (empty = all).
    func pageList(current: Int) -> [UInt32] {
        switch pages {
        case .all: []
        case .current: [UInt32(current)]
        case .range: (max(from, 1)...max(to, max(from, 1))).map { UInt32($0 - 1) }
        }
    }
}

struct ScanCleanDraft: Equatable {
    var pages: OcrPagesChoice = .all
    var from = 1
    var to = 1
    var level: Double = 50
    var edgeShadows = true
    var despeckle = false
}

// MARK: - Helpers

extension Error {
    /// The engine's own sentence for a bridge error, else the system description.
    var bridgeMessage: String {
        guard let e = self as? BridgeError else { return localizedDescription }
        switch e {
        case .Open(let message), .Edit(let message), .Io(let message): return message
        case .PasswordRequired: return String(localized: "This document needs a password.")
        case .WrongPassword: return String(localized: "The password is not correct.")
        case .NoDocument: return String(localized: "That document is no longer open.")
        case .Internal: return String(localized: "The engine stopped responding.")
        }
    }
}

@MainActor
enum CP {
    static var state: ConvertProtectState { ConvertProtectState.shared }

    /// Apply an edit to the active document; failures show in a toast, as upstream does.
    @discardableResult
    static func edit(_ model: AppModel, toast: String? = nil, _ work: (Engine, UInt64) throws -> DocumentSummary) -> Bool {
        guard let tab = model.activeTab else { return false }
        do {
            tab.update(try work(model.engine, tab.id))
            model.refreshCommands()
            if let toast { model.toast(toast) }
            return true
        } catch {
            model.toast(error.bridgeMessage)
            return false
        }
    }

    static func update(_ model: AppModel, document: UInt64, _ summary: DocumentSummary) {
        model.tab(document)?.update(summary)
        model.refreshCommands()
    }

    /// A save panel in the document's folder.
    static func savePanel(name: String, types: [UTType], folder: URL?, title: String? = nil) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = types
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        if let title { panel.title = title }
        if let folder { panel.directoryURL = folder }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func folderPanel(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = String(localized: "Choose")
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func filesPanel(message: String, types: [UTType] = [.pdf]) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = true
        panel.message = message
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func folder(of tab: DocumentTab?) -> URL? { tab?.url?.deletingLastPathComponent() }
}

extension Color {
    init(rgb: [Double]) {
        self.init(.sRGB, red: rgb.count > 0 ? rgb[0] : 0, green: rgb.count > 1 ? rgb[1] : 0, blue: rgb.count > 2 ? rgb[2] : 0)
    }

    var rgbComponents: [Double] {
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return [0, 0, 0] }
        return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
    }
}
