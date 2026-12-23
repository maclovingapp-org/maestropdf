import AppKit
import Foundation
import Observation
import SwiftUI

/// Measurement units for page sizes and margins (upstream `Unit`).
enum MeasureUnit: String, CaseIterable, Identifiable, Codable, Sendable {
    case inches, millimetres, centimetres, points
    var id: String { rawValue }

    var label: String {
        switch self {
        case .inches: "in"
        case .millimetres: "mm"
        case .centimetres: "cm"
        case .points: "pt"
        }
    }

    var perPoint: Double {
        switch self {
        case .points: 1
        case .inches: 1 / 72
        case .millimetres: 25.4 / 72
        case .centimetres: 2.54 / 72
        }
    }

    var decimals: Int { self == .millimetres || self == .points ? 1 : 2 }

    /// "210.0 × 297.0 mm".
    func size(_ width: Double, _ height: Double) -> String {
        let f = "%.\(decimals)f"
        return "\(String(format: f, width * perPoint)) × \(String(format: f, height * perPoint)) \(label)"
    }

    /// Inches in the United States, Liberia and Myanmar; millimetres elsewhere.
    static var system: MeasureUnit {
        let region = Locale.current.region?.identifier ?? "US"
        return ["US", "LR", "MM"].contains(region) ? .inches : .millimetres
    }
}

enum SideChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case left, right
    var id: String { rawValue }
    var title: String { self == .left ? String(localized: "Left") : String(localized: "Right") }
}

enum AnimationEffects: String, CaseIterable, Identifiable, Codable, Sendable {
    case system, on, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: String(localized: "Use system setting")
        case .on: String(localized: "On")
        case .off: String(localized: "Off")
        }
    }
}

enum ScrollSpeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case slow, normal, fast
    var id: String { rawValue }
    var title: String {
        switch self {
        case .slow: String(localized: "Slow")
        case .normal: String(localized: "Normal")
        case .fast: String(localized: "Fast")
        }
    }
}

/// Default page display (Single page / Two-page view).
enum DefaultPageDisplay: String, CaseIterable, Identifiable, Codable, Sendable {
    case single, twoUp
    var id: String { rawValue }
    var title: String { self == .single ? String(localized: "Single page") : String(localized: "Two-page view") }
}

enum DefaultZoom: String, CaseIterable, Identifiable, Codable, Sendable {
    case fitWidth, fitPage, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .fitWidth: String(localized: "Fit to width")
        case .fitPage: String(localized: "Zoom to page level")
        case .custom: String(localized: "Custom")
        }
    }
}

/// Reading colours presets (upstream `ReadingColors`).
enum ReadingPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case off, blackOnWhite, whiteOnBlack, yellowOnBlack, greenOnBlack, custom
    var id: String { rawValue }

    static let presets: [ReadingPreset] = [.off, .blackOnWhite, .whiteOnBlack, .yellowOnBlack, .greenOnBlack]

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .blackOnWhite: String(localized: "Black on white")
        case .whiteOnBlack: String(localized: "White on black")
        case .yellowOnBlack: String(localized: "Yellow on black")
        case .greenOnBlack: String(localized: "Green on black")
        case .custom: String(localized: "Custom")
        }
    }

    /// (text, background) as 0xRRGGBB; Off shows black on white.
    var colors: (UInt32, UInt32) {
        switch self {
        case .off, .blackOnWhite, .custom: (0x000000, 0xFFFFFF)
        case .whiteOnBlack: (0xFFFFFF, 0x000000)
        case .yellowOnBlack: (0xFFFF00, 0x000000)
        case .greenOnBlack: (0x00FF00, 0x000000)
        }
    }
}

extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }

    /// 0xRRGGBB in sRGB.
    var rgbValue: UInt32 {
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return 0 }
        let r = UInt32((c.redComponent * 255).rounded()), g = UInt32((c.greenComponent * 255).rounded()), b = UInt32((c.blueComponent * 255).rounded())
        return (min(r, 255) << 16) | (min(g, 255) << 8) | min(b, 255)
    }
}

/// Every upstream preference that the Mac app keeps (Docs/egui-inventory.md Part D §2.1), saved in
/// UserDefaults under the upstream app's settings key names. Theme and the recent-files limit live on
/// `AppModel` (shared); the engine keeps JavaScript and the date format (applied through
/// `DialogsServices`). Other areas read the values they apply with `Preferences.shared`.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()

    @ObservationIgnored private let defaults = AppModel.storage

    // General & Interface
    var toolsSide: SideChoice { didSet { store(toolsSide.rawValue, "tools_side") } }
    var railSide: SideChoice { didSet { store(railSide.rawValue, "rail_side") } }
    var animationEffects: AnimationEffects { didSet { store(animationEffects.rawValue, "animation_effects") } }
    var reopenLastSession: Bool { didSet { store(reopenLastSession, "reopen_last_session") } }
    var restoreLastView: Bool { didSet { store(restoreLastView, "restore_last_view") } }
    var reloadChangedFiles: Bool { didSet { store(reloadChangedFiles, "reload_changed_files") } }
    var showSecuredNotice: Bool { didSet { store(showSecuredNotice, "show_secured_notice") } }

    // Appearance
    var showPageEdgeShadows: Bool { didSet { store(showPageEdgeShadows, "show_page_edge_shadows") } }
    /// Dark pages in dark mode: page colours inverted on screen only, for reading at night.
    var darkPages: Bool { didSet { store(darkPages, "dark_pages") } }
    var highlightFields: Bool { didSet { store(highlightFields, "highlight_fields") } }
    var readingPreset: ReadingPreset { didSet { store(readingPreset.rawValue, "reading_colors") } }
    var readingText: UInt32 { didSet { store(Int(readingText), "reading_colors.text") } }
    var readingBackground: UInt32 { didSet { store(Int(readingBackground), "reading_colors.background") } }
    var readingOnlyBlack: Bool { didSet { store(readingOnlyBlack, "reading_colors.only_black") } }
    var readingLineArt: Bool { didSet { store(readingLineArt, "reading_colors.line_art") } }

    // Documents and view
    var defaultMode: WorkspaceMode { didSet { store(defaultMode.rawValue, "default_mode") } }
    var defaultDisplay: DefaultPageDisplay { didSet { store(defaultDisplay.rawValue, "default_layout") } }
    var defaultContinuous: Bool { didSet { store(defaultContinuous, "default_continuous") } }
    var defaultPageGaps: Bool { didSet { store(defaultPageGaps, "default_page_gaps") } }
    var defaultZoom: DefaultZoom { didSet { store(defaultZoom.rawValue, "default_zoom") } }
    /// Percent for Custom, 8–6400.
    var defaultZoomPercent: Double { didSet { store(defaultZoomPercent, "default_zoom_percent") } }
    var alwaysDefaultView: Bool { didSet { store(alwaysDefaultView, "always_default_view") } }
    var units: MeasureUnit { didSet { store(units.rawValue, "units") } }
    var scrollSpeed: ScrollSpeed { didSet { store(scrollSpeed.rawValue, "scroll_speed") } }
    var invertMiddleDrag: Bool { didSet { store(invertMiddleDrag, "invert_middle_drag") } }

    // Comment
    /// At most `maxAuthorChars` (the Settings field trims longer input).
    var author: String { didSet { store(author, "author") } }
    var hideEmptyHighlightHover: Bool { didSet { store(hideEmptyHighlightHover, "hide_empty_highlight_hover") } }

    // Fill & Sign
    var flattenFillSign: Bool { didSet { store(flattenFillSign, "flatten_fill_sign") } }
    /// The engine checks and keeps the pattern; this is what is restored at launch.
    var dateFormat: String { didSet { store(dateFormat, "date_format") } }
    /// `nil` follows the interface language.
    var dateLanguage: String? {
        didSet { if let dateLanguage { store(dateLanguage, "date_language") } else { defaults.removeObject(forKey: "date_language") } }
    }

    // JavaScript
    var javascript: Bool { didSet { store(javascript, "javascript") } }

    static let maxAuthorChars = 200

    init() {
        let d = AppModel.storage
        func string(_ key: String) -> String? { d.string(forKey: key) }
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        toolsSide = SideChoice(rawValue: string("tools_side") ?? "") ?? .left
        railSide = SideChoice(rawValue: string("rail_side") ?? "") ?? .right
        animationEffects = AnimationEffects(rawValue: string("animation_effects") ?? "") ?? .system
        // macOS: the first value follows the system's "Close windows when quitting an app" switch.
        reopenLastSession = bool("reopen_last_session", d.object(forKey: "NSQuitAlwaysKeepsWindows") as? Bool ?? false)
        restoreLastView = bool("restore_last_view", true)
        reloadChangedFiles = bool("reload_changed_files", true)
        showSecuredNotice = bool("show_secured_notice", true)
        showPageEdgeShadows = bool("show_page_edge_shadows", true)
        darkPages = bool("dark_pages", false)
        highlightFields = bool("highlight_fields", true)
        readingPreset = ReadingPreset(rawValue: string("reading_colors") ?? "") ?? .off
        readingText = UInt32(truncatingIfNeeded: d.object(forKey: "reading_colors.text") as? Int ?? 0x000000)
        readingBackground = UInt32(truncatingIfNeeded: d.object(forKey: "reading_colors.background") as? Int ?? 0xFFFFFF)
        readingOnlyBlack = bool("reading_colors.only_black", false)
        readingLineArt = bool("reading_colors.line_art", true)
        defaultMode = WorkspaceMode(rawValue: string("default_mode") ?? "") ?? .allTools
        defaultDisplay = DefaultPageDisplay(rawValue: string("default_layout") ?? "") ?? .single
        defaultContinuous = bool("default_continuous", true)
        defaultPageGaps = bool("default_page_gaps", true)
        defaultZoom = DefaultZoom(rawValue: string("default_zoom") ?? "") ?? .fitWidth
        defaultZoomPercent = d.object(forKey: "default_zoom_percent") as? Double ?? 100
        alwaysDefaultView = bool("always_default_view", false)
        units = MeasureUnit(rawValue: string("units") ?? "") ?? MeasureUnit.system
        scrollSpeed = ScrollSpeed(rawValue: string("scroll_speed") ?? "") ?? .normal
        invertMiddleDrag = bool("invert_middle_drag", false)
        author = string("author") ?? NSFullUserName()
        hideEmptyHighlightHover = bool("hide_empty_highlight_hover", false)
        flattenFillSign = bool("flatten_fill_sign", false)
        dateFormat = string("date_format") ?? "m/d/yyyy"
        dateLanguage = string("date_language")
        javascript = bool("javascript", true)
    }

    private func store(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
    }

    /// The reading colours to render with, or `nil` for Off.
    var readingColors: ReadingColorsInfo? {
        switch readingPreset {
        case .off: nil
        case .custom: ReadingColorsInfo(text: readingText, background: readingBackground, onlyBlack: readingOnlyBlack, lineArt: readingLineArt)
        default: ReadingColorsInfo(text: readingPreset.colors.0, background: readingPreset.colors.1, onlyBlack: false, lineArt: true)
        }
    }

    /// The page layout new views start with.
    var defaultLayout: PageLayout {
        switch (defaultDisplay, defaultContinuous) {
        case (.single, true): .continuous
        case (.single, false): .single
        case (.twoUp, true): .twoUpContinuous
        case (.twoUp, false): .twoUp
        }
    }

    /// Apply the view defaults (Documents and view) to a newly opened document's view.
    func applyViewDefaults(to tab: DocumentTab) {
        tab.layout = defaultLayout
        tab.showGaps = defaultPageGaps
        tab.fieldHighlights = highlightFields && tab.summary.formFieldCount > 0
        switch defaultZoom {
        case .fitWidth: tab.fit = .width
        case .fitPage: tab.fit = .page
        case .custom:
            tab.fit = .none
            tab.zoom = min(max(defaultZoomPercent, 8), 6400) / 100
        }
    }

    /// Words the Settings search finds, by category (every label on each page).
    /// Each page's settings by their label, for the Settings search results (the labels the
    /// pages show, so a result scrolls to its row).
    static let settingTitles: [String: [String]] = [
        "general": [
            "Welcome to Maestro PDF", "Tools panel side", "Navigation rail side", "Animation effects",
            "Reopen the files that were open when Maestro PDF last closed",
            "Restore the last view (page, zoom and page display) when a document is opened again",
            "Reload documents when their files change on disk", "Show a notice when a document is secured", "Recent files to keep",
        ].map { String(localized: String.LocalizationValue($0)) },
        "appearance": ["Show page edge shadows", "Appearance mode", "Highlight fields", "Reading colours"].map { String(localized: String.LocalizationValue($0)) },
        "documents": [
            "Default workspace mode", "Default page display", "Continuous scrolling", "Show gaps between pages", "Default zoom",
            "Always use my default zoom and page layout", "Units", "Scroll speed (mouse wheel and arrow keys)", "Invert middle-button drag",
        ].map { String(localized: String.LocalizationValue($0)) },
        "comment": ["Name on new comments", "Hide hover previews for highlights without comment text"].map { String(localized: String.LocalizationValue($0)) },
        "fillsign": ["Flatten Fill & Sign when saving", "Fill & Sign dates"].map { String(localized: String.LocalizationValue($0)) },
        "javascript": ["Enable Acrobat JavaScript"].map { String(localized: String.LocalizationValue($0)) },
    ]

    static let searchWords: [String: [String]] = [
        "general": [
            "general & interface", "tools panel side", "navigation rail side", "left", "right", "animation effects",
            "reopen the files that were open when maestro pdf last closed", "restore the last view (page, zoom and page display) when a document is opened again",
            "reload documents when their files change on disk", "show a notice when a document is secured", "recent files to keep",
        ],
        "appearance": [
            "appearance", "show page edge shadows", "appearance mode", "use system setting", "light", "dark", "light theme", "dark theme",
            "highlight fields", "reading colours", "reading colors", "off", "black on white", "white on black", "yellow on black", "green on black",
            "custom", "text", "page background", "only change the colour of black text or line art", "change the colour of line art as well as text",
        ],
        "documents": [
            "documents and view", "default workspace mode", "all tools", "read", "edit", "convert", "e-sign", "default page display",
            "single page", "two-page view", "continuous scrolling", "show gaps between pages", "default zoom", "fit to width",
            "zoom to page level", "custom", "always use my default zoom and page layout", "units", "in", "mm", "cm", "pt",
            "scroll speed (mouse wheel and arrow keys)", "slow", "normal", "fast", "invert middle-button drag",
        ],
        "comment": ["comment", "name on new comments", "author", "hide hover previews for highlights without comment text"],
        "fillsign": ["fill & sign", "flatten fill & sign when saving", "date format", "fill & sign dates", "pattern", "language", "same as interface"],
        "javascript": ["javascript", "enable acrobat javascript", "scripts"],
    ]
}
