import SwiftUI

/// Settings search inside a page (upstream `PrefSearchContext`): every label that contains the
/// search text shows the match highlighted, the window counts the matches, and the page scrolls
/// to the first one when the search text changes.
enum SettingsSearch {
    /// Non-overlapping, case-insensitive matches of `query` (trimmed) in `text`
    /// (upstream `find_match_ranges`). Dotted and dotless i fold together, as there.
    static func ranges(of query: String, in text: String) -> [Range<String.Index>] {
        let q = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !q.isEmpty else { return [] }
        let folded = fold(text)
        // Folding maps one character to one character, so indices line up by offset.
        guard folded.count == text.count else { return [] }
        var out: [Range<String.Index>] = []
        var start = folded.startIndex
        while start < folded.endIndex, let hit = folded.range(of: q, options: [.caseInsensitive], range: start..<folded.endIndex) {
            let lower = text.index(text.startIndex, offsetBy: folded.distance(from: folded.startIndex, to: hit.lowerBound))
            let upper = text.index(lower, offsetBy: folded.distance(from: hit.lowerBound, to: hit.upperBound))
            out.append(lower..<upper)
            start = hit.upperBound
        }
        return out
    }

    static func count(_ query: String, in texts: [String]) -> Int {
        texts.reduce(0) { $0 + ranges(of: query, in: $1).count }
    }

    private static func fold(_ s: String) -> String {
        String(s.map { c -> Character in
            switch c {
            case "I", "i", "\u{130}", "\u{131}": "i"
            case "Σ", "σ", "ς": "σ"
            default: c
            }
        })
    }

    /// `text` with each match on the find-highlight colour (upstream paints matches yellow with
    /// dark text, in light and dark mode alike).
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var out = AttributedString(text)
        for range in ranges(of: query, in: text) {
            guard let lower = AttributedString.Index(range.lowerBound, within: out),
                  let upper = AttributedString.Index(range.upperBound, within: out) else { continue }
            out[lower..<upper].backgroundColor = Palette.searchHit
            // The find highlight is always light, so its text stays dark in Dark Mode too.
            out[lower..<upper].foregroundColor = Color.black
        }
        return out
    }
}

/// A match a page reports: the label's scroll id and how many times the search text appears.
struct SettingsMatch: Equatable, Sendable {
    let id: String
    let count: Int
}

/// The matches on the shown page, in page order.
struct SettingsMatchesKey: PreferenceKey {
    static let defaultValue: [SettingsMatch] = []
    static func reduce(value: inout [SettingsMatch], nextValue: () -> [SettingsMatch]) {
        value.append(contentsOf: nextValue())
    }
}

/// A setting's label (or note) with the search matches highlighted. `options` are the choices a
/// picker beside it offers: their matches count too, and scroll to this label.
struct SearchLabel: View {
    @Environment(\.settingsSearchQuery) private var query
    let text: String
    var options: [String] = []
    var secondary = false
    /// A section header can't be scrolled to: its matches scroll to this row's id instead
    /// (`SearchLabel.scrollID(…)` of a label in the section, or an id set on a row).
    var anchor: String?

    init(_ text: LocalizedStringResource, options: [String] = [], secondary: Bool = false, anchor: String? = nil) {
        self.init(verbatim: String(localized: text), options: options, secondary: secondary, anchor: anchor)
    }

    init(verbatim text: String, options: [String] = [], secondary: Bool = false, anchor: String? = nil) {
        self.text = text
        self.options = options
        self.secondary = secondary
        self.anchor = anchor
    }

    var body: some View {
        let count = SettingsSearch.count(query, in: [text] + options)
        Group {
            if secondary {
                Text(SettingsSearch.highlighted(text, query: query))
                    .font(Typography.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(SettingsSearch.highlighted(text, query: query))
            }
        }
        .id(SearchLabel.scrollID(text))
        .preference(key: SettingsMatchesKey.self, value: count > 0 ? [SettingsMatch(id: anchor ?? SearchLabel.scrollID(text), count: count)] : [])
    }

    static func scrollID(_ text: String) -> String { "setting:" + text }
}

/// A picker option's title with its matches highlighted (menus and segments draw it as they can).
struct SearchOption: View {
    @Environment(\.settingsSearchQuery) private var query
    let text: String
    init(_ text: LocalizedStringResource) { self.text = String(localized: text) }
    init(verbatim text: String) { self.text = text }
    var body: some View { Text(SettingsSearch.highlighted(text, query: query)) }
}
