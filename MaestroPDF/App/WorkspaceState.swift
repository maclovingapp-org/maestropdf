import Foundation

/// The mode bar's modes (upstream `Mode`). Read has no tab; it's entered with View › Read Mode.
enum WorkspaceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case allTools = "all"
    case read
    case edit
    case convert
    case sign

    var id: String { rawValue }

    /// The modes shown as tabs, in order.
    static let tabs: [WorkspaceMode] = [.allTools, .edit, .convert, .sign]

    var title: String {
        switch self {
        case .allTools: String(localized: "All tools")
        case .read: String(localized: "Read")
        case .edit: String(localized: "Edit")
        case .convert: String(localized: "Convert")
        case .sign: String(localized: "E-Sign")
        }
    }

    /// The left panel a mode opens (upstream `select_mode`).
    var leftPanel: LeftPanel {
        switch self {
        case .allTools, .read: .allTools
        case .edit: .tool("edit")
        case .convert: .tool("export")
        case .sign: .tool("fill_sign")
        }
    }
}

/// What the left tools pane shows.
enum LeftPanel: Hashable, Sendable {
    case allTools
    /// A catalogue group's panel, by group id.
    case tool(String)
    case calculationOrder
    case organize
}

/// The right inspector panels, in rail order.
enum RightPanel: String, CaseIterable, Identifiable, Codable, Sendable {
    case comments, bookmarks, pages, fields, layers, attachments, signatures, accessibility, tags, search, compare, assistant

    var id: String { rawValue }

    /// Panels listed on the rail (Search and Compare open from commands).
    static let rail: [RightPanel] = [.comments, .bookmarks, .pages, .fields, .layers, .attachments, .signatures, .accessibility, .tags, .assistant]

    var title: String {
        switch self {
        case .comments: String(localized: "Comments")
        case .bookmarks: String(localized: "Bookmarks")
        case .pages: String(localized: "Pages")
        case .fields: String(localized: "Fields")
        case .layers: String(localized: "Layers")
        case .attachments: String(localized: "Attachments")
        case .signatures: String(localized: "Signatures")
        case .accessibility: String(localized: "Accessibility Checker")
        case .tags: String(localized: "Tags")
        case .search: String(localized: "Search")
        case .compare: String(localized: "Compare")
        case .assistant: String(localized: "Assistant")
        }
    }

    /// The rail tooltip.
    var railLabel: String {
        switch self {
        case .pages: String(localized: "Page thumbnails")
        case .fields: String(localized: "Form fields")
        case .assistant: String(localized: "Assistant (Apple Intelligence)")
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .comments: Symbols.name(for: "message-square-text")
        case .bookmarks: Symbols.name(for: "bookmark")
        case .pages: Symbols.name(for: "files")
        case .fields: Symbols.name(for: "text-cursor-input")
        case .layers: Symbols.name(for: "layers")
        case .attachments: Symbols.name(for: "paperclip")
        case .signatures: Symbols.name(for: "signature")
        case .accessibility: Symbols.name(for: "accessibility")
        case .tags: Symbols.name(for: "tag")
        case .search: Symbols.name(for: "search")
        case .compare: Symbols.name(for: "git-compare")
        case .assistant: Symbols.name(for: "sparkles")
        }
    }
}

/// The quick tool in use on the canvas (upstream `QuickTool`). Feature areas extend the payloads.
enum QuickTool: Hashable, Sendable {
    case select
    case hand
    case comment(String)
    case measure(String)
    case crop
    case enhanceCamera
    case fill(String)
    case field(String)
    case redact
    case addText
    case editText
    case stamp(String)
    case customStamp(Int)
    case link
    case signArea(certify: Bool)
    case marqueeZoom
    case snapshot
    case columnSelect
}

/// The display theme (the upstream app's moon button cycles these).
enum ThemePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case system, light, dark
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: String(localized: "Auto")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var next: ThemePreference {
        switch self {
        case .system: .light
        case .light: .dark
        case .dark: .system
        }
    }
}
