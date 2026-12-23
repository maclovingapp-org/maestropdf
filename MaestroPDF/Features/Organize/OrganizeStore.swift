import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Organize pages state that upstream keeps on the view and the app: the ⇧-click anchor, the grid
/// zoom, the page clipboard, where the next insert goes, and the dialog drafts.
@MainActor
@Observable
final class OrganizeStore {
    static let shared = OrganizeStore()

    /// Grid zoom range and step (upstream `GRID_ZOOM_RANGE`, `GRID_ZOOM_STEP`).
    static let zoomRange: ClosedRange<Double> = 0.5...3.0
    static let zoomStep = 1.25

    /// The grid's page size, shared by every document (upstream `organize_zoom`, saved).
    var gridZoom: Double = OrganizeStore.savedZoom() {
        didSet { AppModel.storage.set(gridZoom, forKey: "organizeZoom") }
    }
    /// Anchor for ⇧-click ranges, per document.
    var anchors: [UInt64: Int] = [:]
    /// Copied or cut pages.
    var clip: PageClip?
    /// The gap a grid "+" chose for the next Insert from file (0 = before the first page).
    var insertAt: Int?
    /// The page the grid should scroll to once (opening Organize on the page being read).
    var reveal: Int?

    // Dialog drafts (they persist between openings, as the upstream app's do).
    var rotate = RotateDraft()
    var extract = ExtractDraft()
    var split = SplitDraft()
    var replace: ReplaceDraft?
    var number = NumberDraft()
    var pageProps: PagePropsDraft?
    var boxes = BoxesDraft()

    private static func savedZoom() -> Double {
        let z = AppModel.storage.double(forKey: "organizeZoom")
        return z == 0 ? 1 : min(max(z, zoomRange.lowerBound), zoomRange.upperBound)
    }

    func setZoom(_ z: Double) {
        gridZoom = min(max(z, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }
}

// MARK: - Drafts

struct RotateDraft: Equatable {
    /// Degrees clockwise: 90, 180 or 270.
    var degrees: Int64 = 90
    enum Which: Int { case all, selection, range }
    var which: Which = .all
    var from = 1
    var to = 1
    var parity: PageParityFilter = .both
    var orientation: PageOrientationFilter = .both
}

struct ExtractDraft: Equatable {
    var separate = false
    var delete = false
    var name = ""
    var pages = ""
}

enum SplitMode: Hashable { case pages, selection, size, bookmarks }

struct SplitDraft: Equatable {
    var every = 1
    var mode: SplitMode = .pages
    var sizeMB = 2.0
}

struct ReplaceDraft: Equatable {
    let document: UInt64
    let generation: UInt64
    let path: String
    let name: String
    let sourcePages: Int
    var from: Int
    var to: Int
    var sourceFrom = 1
    /// The selection when the dialog opened (0-based): OK replaces these until the range is edited.
    let pages: [Int]
    var rangeEdited = false
}

struct NumberDraft: Equatable {
    var from = 1
    var to = 1
    var style: PageLabelStyle = .decimal
    var prefix = ""
    var start = 1
}

struct PagePropsDraft: Equatable {
    let document: UInt64
    let generation: UInt64
    let pages: [Int]
    let before: PageTabOrder?
    var tabOrder: PageTabOrder?
}

/// Lengths in Set Page Boxes (upstream `Unit`).
enum LengthUnit: String, CaseIterable, Identifiable {
    case millimetres, centimetres, inches, points
    var id: String { rawValue }

    var label: String {
        switch self {
        case .points: "pt"
        case .inches: "in"
        case .millimetres: "mm"
        case .centimetres: "cm"
        }
    }

    /// Units per PDF point.
    var perPoint: Double {
        switch self {
        case .points: 1
        case .inches: 1 / 72
        case .millimetres: 25.4 / 72
        case .centimetres: 2.54 / 72
        }
    }

    var decimals: Int {
        switch self {
        case .millimetres, .points: 1
        case .inches, .centimetres: 2
        }
    }

    /// The unit chosen in Settings ▸ Units (which starts at the region's own).
    @MainActor static var preferred: LengthUnit { LengthUnit(Preferences.shared.units) }

    init(_ unit: MeasureUnit) {
        switch unit {
        case .inches: self = .inches
        case .millimetres: self = .millimetres
        case .centimetres: self = .centimetres
        case .points: self = .points
        }
    }
}

struct BoxesDraft: Equatable {
    var which: PageBoxKind = .crop
    var unit: LengthUnit = .inches
    /// Margins in points: left, bottom, right, top.
    var margins: [Double] = [0, 0, 0, 0]
    enum Range: Equatable { case all, current, pages(Int, Int) }
    var range: Range = .all
    /// The page and box the margins were seeded from (re-seed when either changes).
    var seeded: (page: Int, box: PageBoxKind)?

    static func == (a: BoxesDraft, b: BoxesDraft) -> Bool {
        a.which == b.which && a.unit == b.unit && a.margins == b.margins && a.range == b.range
            && a.seeded?.page == b.seeded?.page && a.seeded?.box == b.seeded?.box
    }

    /// The pages (0-based) the dialog applies to.
    func pages(current: Int, count: Int) -> [Int] {
        switch range {
        case .all: return Array(0..<count)
        case .current: return [min(current, max(0, count - 1))]
        case .pages(let a, let b):
            let lo = max(a, 1) - 1, hi = min(b, count)
            return lo < hi ? Array(lo..<hi) : []
        }
    }
}

// MARK: - Errors

extension Error {
    /// The engine's English message for a bridge error, else the system description.
    var organizeMessage: String {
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
