import SwiftUI

/// A Settings category. The Dialogs area adds the full set of upstream preferences; each category's
/// page is registered in `SettingsRegistry`.
struct SettingsCategory: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String
    /// Words that find this page from the Settings search.
    let keywords: [String]
    /// The page's settings by label: the search lists the ones that match.
    var settings: [String] = []
}

@MainActor
enum SettingsRegistry {
    static var categories: [SettingsCategory] = [
        SettingsCategory(id: "general", title: String(localized: "General"), symbol: "gearshape", keywords: ["appearance", "theme", "recent"]),
    ]
    static var pages: [String: @MainActor () -> AnyView] = [
        "general": { AnyView(GeneralSettingsPage()) },
    ]

    static func add(_ category: SettingsCategory, page: @escaping @MainActor () -> AnyView) {
        categories.removeAll { $0.id == category.id }
        categories.append(category)
        pages[category.id] = page
    }
}

/// The Macloving Settings layout: persistent category sidebar with search, compact leading page
/// title, grouped native controls.
struct SettingsWindow: View {
    @Environment(AppModel.self) private var model
    @State private var selection: String
    @State private var query = ""
    /// The search matches on the shown page (the upstream app's "{n} matches" badge).
    @State private var matches = 0
    /// The setting a search result asked to show (its row's scroll id).
    @State private var target: String?
    @FocusState private var searchFocused: Bool

    init(selection: String = "general") {
        _selection = State(initialValue: selection)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                // Return opens the first match; the arrow keys move through the matches.
                BarSearchField(text: $query, prompt: String(localized: "Search"), height: 28, focus: $searchFocused) {
                    if let first = filtered.first { selection = first.id }
                }
                .onKeyPress(.downArrow) { move(by: 1) }
                .onKeyPress(.upArrow) { move(by: -1) }
                .onKeyPress(.escape) {
                    guard !query.isEmpty else { return .ignored }
                    query = ""
                    return .handled
                }
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(matches == 1 ? String(localized: "1 match") : String(localized: "\(matches) matches"))
                        .font(Typography.secondary)
                        .foregroundStyle(matches > 0 ? Palette.accent : .secondary)
                        .monospacedDigit()
                        .padding(.horizontal, 12)
                        .accessibilityLabel(Text(matches == 1 ? String(localized: "1 match on this page") : String(localized: "\(matches) matches on this page")))
                }
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(filtered) { category in
                            Button { selection = category.id } label: {
                                CompactRow(symbol: category.symbol, title: category.title, isSelected: selection == category.id)
                            }
                            .buttonStyle(.plain)
                        }
                        let hits = settingHits
                        if !hits.isEmpty {
                            Text("Settings")
                                .font(Typography.secondaryEmphasis)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(hits, id: \.id) { hit in
                                Button {
                                    selection = hit.category.id
                                    target = SearchLabel.scrollID(hit.title)
                                } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(SettingsSearch.highlighted(hit.title, query: query))
                                            .font(Typography.body)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text(hit.category.title).font(Typography.secondary).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("\(hit.title), \(hit.category.title)"))
                            }
                        }
                        if filtered.isEmpty && hits.isEmpty {
                            Text("No Results").font(Typography.secondary).foregroundStyle(.secondary).padding(.top, 12)
                        }
                    }
                }
            }
            // Below the traffic lights: the sidebar runs the full height of the window, as in
            // System Settings.
            .padding(.top, Self.trafficLightClearance)
            // The search capsule and the row highlights share one leading edge.
            .padding(.horizontal, Metrics.rowListInset)
            .padding(.bottom, 12)
            .frame(width: 210)
            // Black in both appearances, like the main window's frame.
            .environment(\.colorScheme, .dark)
            .background { FrameBackdrop() }

            VStack(alignment: .leading, spacing: 0) {
                // The title sits on the grouped form's own leading guide, the edge of its cards.
                // Just below the title bar strip (which macOS blurs), level with the sidebar's search.
                Text(SettingsRegistry.categories.first { $0.id == selection }?.title ?? "")
                    .font(Typography.title)
                    .frame(height: Self.titleRowHeight)
                    .padding(.top, Self.trafficLightClearance - 2)
                    .padding(.horizontal, Self.formMargin)
                    .accessibilityAddTraits(.isHeader)
                // Each page is a grouped Form, the only scroller, filling the content pane.
                if let page = SettingsRegistry.pages[selection] {
                    page().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .environment(\.settingsSearchQuery, query)
                        .environment(\.settingsScrollTarget, target)
                        .onPreferenceChange(SettingsMatchesKey.self) { found in matches = found.reduce(0) { $0 + $1.count } }
                        // A new page reports its own matches.
                        .id(selection)
                }
            }
            .frame(width: 520, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Palette.window)
        }
        .frame(minHeight: 520)
        .appStyle()
        // No title bar strip, title or separator: the sidebar and the page reach the top edge.
        .ignoresSafeArea()
        // No title or title bar fill, so no opaque strip and separator above the page.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(SettingsWindowChrome())
        #if DEBUG
        // Screenshot automation: `--settings-search <text>` types into the search field.
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "--settings-search"), args.indices.contains(i + 1) { query = args[i + 1] }
        }
        #endif
        .onChange(of: query) { _, _ in
            target = nil
            if let first = filtered.first ?? settingHits.first?.category, !filtered.contains(where: { $0.id == selection }) { selection = first.id }
        }
    }

    /// The leading margin a grouped Form gives its section cards on macOS.
    static let formMargin: CGFloat = 20
    /// The height of the page title's row (centred on the sidebar's search field).
    static let titleRowHeight: CGFloat = 32
    /// Space kept above the sidebar's search for the traffic lights.
    static let trafficLightClearance: CGFloat = 48

    /// Moves the selection through the search matches.
    private func move(by step: Int) -> KeyPress.Result {
        let list = filtered
        guard !list.isEmpty else { return .ignored }
        let index = list.firstIndex { $0.id == selection } ?? (step > 0 ? -1 : list.count)
        selection = list[min(max(index + step, 0), list.count - 1)].id
        return .handled
    }

    /// Single settings whose label contains the search text, in category order.
    private var settingHits: [(id: String, category: SettingsCategory, title: String)] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return SettingsRegistry.categories.flatMap { category in
            category.settings
                .filter { !SettingsSearch.ranges(of: q, in: $0).isEmpty }
                .map { (id: category.id + "/" + $0, category: category, title: $0) }
        }
    }

    private var filtered: [SettingsCategory] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return SettingsRegistry.categories }
        return SettingsRegistry.categories.filter { $0.title.lowercased().contains(q) || $0.keywords.contains { $0.contains(q) } }
    }
}

struct GeneralSettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Appearance", selection: $model.theme) {
                    ForEach(ThemePreference.allCases) { Text($0.title).tag($0) }
                }
                Stepper("Recent files: \(model.recentLimit)", value: $model.recentLimit, in: 0...50)
            }
        }
        .formStyle(.grouped)
    }
}

extension EnvironmentValues {
    /// The Settings search text, so a page can highlight and scroll to matching settings.
    @Entry var settingsSearchQuery = ""
    /// The setting row a search result asked the page to scroll to.
    @Entry var settingsScrollTarget: String? = nil
}

/// Gives the Settings window the System Settings frame: a transparent, untitled title bar with no
/// separator, and content running under it (the traffic lights stay real and in place).
private struct SettingsWindowChrome: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}
}
