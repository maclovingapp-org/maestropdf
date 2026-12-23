import AppKit
import Observation
import SwiftUI

/// The Review tools' state (upstream keeps it on the app and each document view): measuring,
/// comparing, the accessibility checker, the tags editor, custom stamps, guided actions and the
/// JavaScript console. One per app, like `AppModel`.
@MainActor
@Observable
final class ReviewToolsStore {
    static let shared = ReviewToolsStore()

    // Measure (per document view)
    var measure: [UInt64: MeasureState] = [:]
    func measureState(_ tab: DocumentTab) -> MeasureState {
        if let s = measure[tab.id] { return s }
        let s = MeasureState()
        measure[tab.id] = s
        return s
    }

    // Compare
    var comparison: CompareState?
    var compareOld: UInt64?
    var comparePages = ""

    // Accessibility
    var a11yOptions = A11yOptions()
    var a11y = A11yState()
    /// Rules skipped by hand, per document (kept skipped when checking again).
    var a11ySkipped: [UInt64: Set<String>] = [:]
    var altDraft = AltDraft()
    @ObservationIgnored let rules: [A11yRuleInfo] = a11yRules()
    @ObservationIgnored let categories: [String] = a11yCategories()

    // Tags
    var tags = TagsState()
    /// The tag list and the selected tag's content per (document, revision): walking the structure
    /// tree is too slow to repeat on every redraw of a large tagged PDF.
    @ObservationIgnored var tagCache: (document: UInt64, revision: Int, tags: [TagRecord])?
    @ObservationIgnored var tagContentCache: (document: UInt64, revision: Int, tag: TagID, items: [TagContentRecord])?

    // Stamps
    var customStamps: [CustomStamp] = [] { didSet { CustomStamp.save(customStamps) } }
    var stampDraft: StampDraft?
    @ObservationIgnored let stamps: [StampInfo] = stampKinds()

    // Guided actions
    var customActions: [GuidedAction] = [] { didSet { GuidedActionCoding.save(customActions) } }
    var wizardSelected: String?
    var wizardEditing: ActionDraft?
    var actionRunning = false

    // JavaScript
    var consoleInput = ""
    var consoleLog: [String] = []
    var docScriptName = ""
    var docScript = ""

    private init() {
        customStamps = CustomStamp.load()
        customActions = GuidedActionCoding.load()
    }

    /// The comment author (the upstream app's Preferences ▸ Commenting ▸ Author; the account's name here).
    static var author: String {
        let stored = AppModel.storage.string(forKey: "author")?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? NSFullUserName() : stored
    }
}

// MARK: - Measure

/// The measure tools (upstream `measure_ui::Tool`).
enum MeasureTool: String, CaseIterable, Sendable {
    case distance, perimeter, area, calibrate

    var kind: MeasureKind {
        switch self {
        case .area: .area
        case .perimeter: .perimeter
        default: .distance
        }
    }
}

/// The display unit lengths are measured in where a page sets no scale: Settings ▸ Units
/// (the upstream app's Units preference, whose first value comes from the region).
@MainActor
enum MeasureDisplayUnit {
    static var unit: MeasureUnit { Preferences.shared.units }
    static var perPoint: Double { unit.perPoint }
    static var label: String { unit.label }
}

@MainActor
@Observable
final class MeasureState {
    var points: [DisplayPoint] = []
    var page: Int?
    var tool: MeasureTool?
    var reading: MeasureReading?
    var scale: MeasureScale?
    var error: String?
    var snapEnabled = true
    var snaps = MeasureSnapOptions(endpoints: true, midpoints: true, intersections: true, paths: true)
    var sensitivity: Double = 6
    /// The page side of the drawing scale, in its page unit.
    var drawingPoints: Double = 1
    var realDistance: Double = 1
    var unit = "in"
    /// The unit picked for the page side; `nil` follows `unit`.
    var pageUnit: MeasurePageUnit?
    /// The "1:N" field, as typed.
    var ratioText = ""
    var ratioDirty = false
    var precision: Int = 2
    var name = String(localized: "Drawing scale")
    var wholePage = true
    var rect: [Double] = [0, 0, 100, 100]
    var label = ""
    var seededPage: Int?
    /// The pointer on the page being measured (view points), snapped.
    var hover: DisplayPoint?
    var hoverPage: Int?
    var snapKind: MeasureSnapKind?
    var listing: MeasurementListing?
    var listingError: String?
    var listingRevision = -1

    func cancel() {
        points.removeAll()
        page = nil
        reading = nil
        scale = nil
    }
}

// MARK: - Compare

struct CompareState {
    let old: UInt64
    let new: UInt64
    var result: FileComparison
    var selected: Int?
    var sideBySide: Bool
    /// The two files on top of each other (old over new), faded by `overlayMix` (0 new … 1 old).
    var overlay = false
    var overlayMix = 0.5
    var showText = true
    var showVisual = true
}

// MARK: - Accessibility

/// The Accessibility Checker Options (kept for the session, like the upstream app's).
struct A11yOptions: Equatable {
    var rules: Set<String> = Set(a11yRules().filter(\.onByDefault).map(\.id))
    var allPages = true
    var from = 1
    var to = 1
    var createReport = false
    var showDialog = true
    var category = "Document"
}

struct A11yState {
    var document: UInt64?
    var results: [A11yRuleResult] = []
    var previous: [A11yRuleResult]?
    var options: A11yCheckOptions?
    var collapsed: Set<String> = []
    var expanded: Set<String> = []
    var explain: String?

    func count(_ status: A11yStatus, in results: [A11yRuleResult]? = nil) -> Int {
        (results ?? self.results).filter { $0.status == status }.count
    }
}

struct AltDraft {
    var document: UInt64?
    var figures: [FigureRecord] = []
    var index = 0
    var texts: [String] = []
    var decorative: [Bool] = []
}

// MARK: - Tags

struct TagsState {
    var document: UInt64?
    var selected: TagID?
    var collapsed: Set<TagID> = []
    var query = ""
    var draft = TagDraft(kind: "", title: "", actualText: "", alt: "", language: "")
}

struct TagID: Hashable {
    let num: UInt32
    let generation: UInt16
}

extension TagRecord {
    var tagID: TagID { TagID(num: num, generation: generation) }
    var parentID: TagID? { parentNum.map { TagID(num: $0, generation: parentGeneration ?? 0) } }
    var draft: TagDraft { TagDraft(kind: kind, title: title ?? "", actualText: actualText ?? "", alt: alt ?? "", language: language ?? "") }

    /// Whether `draft` differs from the tag (an unsaved edit).
    func differs(from draft: TagDraft) -> Bool {
        func norm(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }
        return norm(draft.kind) != norm(kind) || norm(draft.title) != norm(title) || norm(draft.actualText) != norm(actualText)
            || norm(draft.alt) != norm(alt) || norm(draft.language) != norm(language)
    }
}

// MARK: - Stamps

/// A custom stamp in the user's library (upstream `CustomStamp`, persisted with the settings).
struct CustomStamp: Codable, Equatable, Identifiable {
    var id = UUID()
    var category: String
    var name: String
    /// The source file's name (its extension tells images from PDFs).
    var file: String
    var page: UInt32 = 0
    var data: Data

    private static let key = "customStamps"

    static func load() -> [CustomStamp] {
        guard let data = AppModel.storage.data(forKey: key),
              let stamps = try? JSONDecoder().decode([CustomStamp].self, from: data) else { return [] }
        return stamps.filter { UInt64($0.data.count) <= maxStampBytes() }
    }

    static func save(_ stamps: [CustomStamp]) {
        if let data = try? JSONEncoder().encode(stamps) { AppModel.storage.set(data, forKey: key) }
    }
}

struct StampDraft {
    var file: String
    var data: Data
    var category: String
    var name: String
}

// MARK: - Guided actions

struct ActionDraft {
    /// The name the action had (nil: a new action).
    var original: String?
    var action: GuidedAction
    var add = 0
}

/// Saved actions as JSON (`[{name, description, steps: [[id, arg], …]}]`, the upstream app's format).
enum GuidedActionCoding {
    private static let key = "customActions"

    static func encode(_ actions: [GuidedAction]) -> Data? {
        let list: [[String: Any]] = actions.map { a in
            ["name": a.name, "description": a.description, "steps": a.steps.map { [$0.id, $0.arg ?? ""] }]
        }
        return try? JSONSerialization.data(withJSONObject: list)
    }

    static func decode(_ data: Data) -> [GuidedAction] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        let all = actionSteps()
        return list.compactMap { a in
            guard let name = a["name"] as? String, let steps = a["steps"] as? [[String]] else { return nil }
            let decoded: [ActionStep] = steps.compactMap { s in
                guard let id = s.first, var step = all.first(where: { $0.id == id }) else { return nil }
                if step.arg != nil { step.arg = s.count > 1 ? s[1] : "" }
                return step
            }
            return GuidedAction(name: name, description: a["description"] as? String ?? "", steps: decoded, builtin: false)
        }
    }

    static func load() -> [GuidedAction] {
        AppModel.storage.data(forKey: key).map(decode) ?? []
    }

    static func save(_ actions: [GuidedAction]) {
        if let data = encode(actions) { AppModel.storage.set(data, forKey: key) }
    }
}
