import AppKit
import SwiftUI

/// The app's icon set: Lucide line icons (ISC), built into custom symbols by
/// `Scripts/generate-symbols.swift`. Views keep naming SF Symbols; `Image(icon:)` draws the Lucide
/// icon for that name, or the SF Symbol itself where there is none.
enum LineIcons {
    /// The custom symbol for an SF Symbol name, or nil.
    static func asset(for symbol: String) -> String? {
        map[symbol].map { "lucide." + $0 }
    }

    /// Choices where several Lucide names share one SF Symbol, and symbols only the app's own views name.
    static let preferred: [String: String] = [
        "arrow.2.squarepath": "replace",
        "arrow.counterclockwise": "rotate-ccw",
        "arrow.down.right.and.arrow.up.left": "minimize-2",
        "arrow.left.and.right": "move-horizontal",
        "arrow.up.forward.app": "external-link",
        "arrow.up.left.and.arrow.down.right": "maximize-2",
        "bookmark.fill": "bookmark",
        "checkmark": "check",
        "checkmark.circle": "circle-check",
        "checkmark.circle.fill": "circle-check",
        "checkmark.shield": "shield-check",
        "circle.lefthalf.filled": "contrast",
        "clock": "clock",
        "clock.arrow.circlepath": "clock",
        "doc.badge.gearshape": "file-pen-line",
        "doc.badge.plus": "file-plus",
        "doc.on.doc": "files",
        "doc.plaintext": "file-text",
        "doc.richtext": "file-text",
        "doc.viewfinder": "scan-text",
        "ellipsis": "ellipsis",
        "exclamationmark.triangle.fill": "triangle-alert",
        "folder": "folder",
        "info.circle.fill": "info",
        "line.diagonal": "minus",
        "link": "link",
        "message": "message-square",
        "paintpalette": "palette",
        "pencil.tip": "pencil",
        "photo.on.rectangle": "image",
        "pin.fill": "pin",
        "questionmark.circle.fill": "circle-help",
        "slider.horizontal.3": "sliders-horizontal",
        "square.stack.3d.up": "layers",
        "text.bubble": "message-square-text",
        "text.magnifyingglass": "search",
        "text.viewfinder": "scan-text",
        "textformat.size": "a-large-small",
        "trash": "trash-2",
        "wand.and.stars": "wand-sparkles",
        "xmark.circle.fill": "circle-x",
        "xmark.octagon.fill": "circle-x",
    ]

    static let map: [String: String] = {
        // Sorted, so a shared SF Symbol always resolves to the same Lucide name.
        var out: [String: String] = [:]
        for (lucide, symbol) in Symbols.map.sorted(by: { $0.key < $1.key }) where out[symbol] == nil { out[symbol] = lucide }
        return out.merging(preferred) { _, chosen in chosen }
    }()
}

extension Image {
    /// The app's line icon for an SF Symbol name. It follows the font's size and weight.
    init(icon symbol: String) {
        if let asset = LineIcons.asset(for: symbol) { self.init(asset) } else { self.init(systemName: symbol) }
    }
}

extension Label where Title == Text, Icon == Image {
    init(_ title: LocalizedStringKey, icon: String) {
        self.init { Text(title) } icon: { Image(icon: icon) }
    }

    @_disfavoredOverload
    init(_ title: String, icon: String) {
        self.init { Text(title) } icon: { Image(icon: icon) }
    }
}

extension NSImage {
    /// The app's line icon for an SF Symbol name, for AppKit menus.
    static func icon(_ symbol: String) -> NSImage? {
        LineIcons.asset(for: symbol).flatMap { NSImage(named: $0) } ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
}
