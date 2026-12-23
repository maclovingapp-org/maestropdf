import SwiftUI

/// The commenting tools as upstream labels and groups them (`tools/comments.rs`).
extension CommentTool: CaseIterable, Identifiable {
    public static var allCases: [CommentTool] {
        [.note, .textBox, .highlight, .underline, .strikeOut, .squiggly, .freehandHighlight, .ink, .line, .arrow,
         .rectangle, .oval, .polygon, .polyLine, .cloud, .callout, .caret, .replaceText, .attach, .eraser]
    }

    public var id: String { command }

    /// The quick-bar flyout groups, in Acrobat's order: Comment ▸, Highlight ▸, Draw ▸.
    static let groups: [[CommentTool]] = [
        [.note, .textBox, .callout, .attach],
        [.highlight, .freehandHighlight, .underline, .strikeOut, .squiggly, .caret, .replaceText],
        [.ink, .line, .arrow, .rectangle, .oval, .polyLine, .polygon, .cloud, .eraser],
    ]

    /// The registry command id.
    var command: String {
        switch self {
        case .note: "comment.note"
        case .textBox: "comment.freetext"
        case .highlight: "comment.highlight"
        case .underline: "comment.underline"
        case .strikeOut: "comment.strikeout"
        case .squiggly: "comment.squiggly"
        case .freehandHighlight: "comment.freehand_highlight"
        case .ink: "comment.ink"
        case .line: "comment.line"
        case .arrow: "comment.arrow"
        case .rectangle: "comment.square"
        case .oval: "comment.circle"
        case .polygon: "comment.polygon"
        case .polyLine: "comment.polyline"
        case .cloud: "comment.cloud"
        case .callout: "comment.callout"
        case .caret: "comment.caret"
        case .replaceText: "comment.replace"
        case .attach: "comment.attach"
        case .eraser: "comment.eraser"
        }
    }

    init?(command: String) {
        guard let tool = CommentTool.allCases.first(where: { $0.command == command }) else { return nil }
        self = tool
    }

    var label: String {
        switch self {
        case .note: String(localized: "Add a sticky note")
        case .textBox: String(localized: "Add a text box")
        case .highlight: String(localized: "Highlight")
        case .underline: String(localized: "Underline")
        case .strikeOut: String(localized: "Strikethrough")
        case .squiggly: String(localized: "Squiggly underline")
        case .freehandHighlight: String(localized: "Freehand-Highlight")
        case .ink: String(localized: "Draw")
        case .line: String(localized: "Line")
        case .arrow: String(localized: "Arrow")
        case .rectangle: String(localized: "Rectangle")
        case .oval: String(localized: "Oval")
        case .polygon: String(localized: "Polygon")
        case .polyLine: String(localized: "Connected lines")
        case .cloud: String(localized: "Cloud")
        case .callout: String(localized: "Add a callout")
        case .caret: String(localized: "Insert text")
        case .replaceText: String(localized: "Replace text")
        case .attach: String(localized: "Attach file")
        case .eraser: String(localized: "Eraser")
        }
    }

    /// The engine (Lucide) icon name.
    var icon: String {
        switch self {
        case .note: "message-square-plus"
        case .textBox: "type"
        case .highlight, .freehandHighlight: "highlighter"
        case .underline: "underline"
        case .strikeOut: "strikethrough"
        case .squiggly, .polyLine: "spline"
        case .ink: "pencil"
        case .line: "minus"
        case .arrow: "move-right"
        case .rectangle: "square"
        case .oval: "circle"
        case .polygon: "pentagon"
        case .cloud: "cloud"
        case .callout: "message-square-quote"
        case .caret: "text-cursor-input"
        case .replaceText: "replace"
        case .attach: "paperclip"
        case .eraser: "eraser"
        }
    }

    var symbol: String { Symbols.name(for: icon) }

    var group: Int { Self.groups.firstIndex { $0.contains(self) } ?? 0 }

    var isMarkup: Bool { [.highlight, .underline, .strikeOut, .squiggly].contains(self) }
    /// Marks text by a drag across it (the markup tools and Replace text).
    var selectsText: Bool { isMarkup || self == .replaceText }
    /// Draws with a drag gesture.
    var draws: Bool { [.ink, .freehandHighlight, .line, .arrow, .rectangle, .oval, .eraser].contains(self) }
    /// Places points one click at a time.
    var clicksPoints: Bool { [.polygon, .polyLine, .cloud].contains(self) }
    var hasWidth: Bool { draws || clicksPoints || self == .textBox || self == .callout }
    var minWidth: Double { self == .textBox || self == .callout ? 0 : 0.5 }
    var hasBorderColor: Bool { self == .textBox || self == .callout }
    var hasFill: Bool { [.rectangle, .oval, .polygon, .cloud, .textBox, .callout].contains(self) }
    var isFreehand: Bool { self == .ink || self == .freehandHighlight || self == .eraser }
}

/// The ten comment swatches (upstream `SWATCHES`).
enum CommentSwatches {
    static let all: [(name: String, color: CommentColor)] = [
        (String(localized: "Yellow"), CommentColor(red: 1, green: 0.94, blue: 0)),
        (String(localized: "Orange"), CommentColor(red: 1, green: 0.54, blue: 0)),
        (String(localized: "Red"), CommentColor(red: 0.89, green: 0.13, blue: 0.13)),
        (String(localized: "Pink"), CommentColor(red: 1, green: 0.37, blue: 0.64)),
        (String(localized: "Purple"), CommentColor(red: 0.54, green: 0.25, blue: 0.82)),
        (String(localized: "Blue"), CommentColor(red: 0, green: 0.47, blue: 0.84)),
        (String(localized: "Light blue"), CommentColor(red: 0.36, green: 0.75, blue: 0.98)),
        (String(localized: "Green"), CommentColor(red: 0.18, green: 0.62, blue: 0.36)),
        (String(localized: "Gray"), CommentColor(red: 0.5, green: 0.5, blue: 0.5)),
        (String(localized: "Black"), CommentColor(red: 0, green: 0, blue: 0)),
    ]

    static func same(_ a: CommentColor, _ b: CommentColor) -> Bool {
        abs(a.red - b.red) < 0.02 && abs(a.green - b.green) < 0.02 && abs(a.blue - b.blue) < 0.02
    }

    static func name(of c: CommentColor) -> String? { all.first { same($0.color, c) }?.name }
}

extension CommentColor {
    /// A colour from the document (an annotation's or a tool's), drawn as it is in both themes.
    var swiftUI: Color { Color(.sRGB, red: red, green: green, blue: blue) }

    init(_ color: NSColor) {
        let c = color.usingColorSpace(.sRGB) ?? color
        self.init(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }

    var hex: String {
        let b = { (v: Double) in Int((min(max(v, 0), 1) * 255).rounded(.down)) }
        return String(format: "#%02X%02X%02X", b(red), b(green), b(blue))
    }
}

extension CommentStatus: CaseIterable {
    /// Set status order (upstream: None, Accepted, Cancelled, Completed, Rejected).
    public static var allCases: [CommentStatus] { [.none, .accepted, .cancelled, .completed, .rejected] }

    var title: String {
        switch self {
        case .none: String(localized: "None")
        case .accepted: String(localized: "Accepted")
        case .cancelled: String(localized: "Cancelled")
        case .completed: String(localized: "Completed")
        case .rejected: String(localized: "Rejected")
        }
    }
}

/// A status reply's badge (upstream `status_badge`): icon, label and colour.
enum StatusBadge {
    static func of(_ state: String?) -> (symbol: String, label: String, color: Color)? {
        switch state {
        case "Accepted": (Symbols.name(for: "thumbs-up"), String(localized: "Accepted"), Palette.success)
        case "Rejected": (Symbols.name(for: "thumbs-down"), String(localized: "Rejected"), Palette.danger)
        case "Cancelled": (Symbols.name(for: "circle-x"), String(localized: "Cancelled"), Color.secondary)
        case "Completed": (Symbols.name(for: "check"), String(localized: "Completed"), Palette.success)
        default: nil
        }
    }
}
