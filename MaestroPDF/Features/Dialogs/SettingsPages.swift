import MaclovingOnboarding
import AppKit
import SwiftUI

/// the upstream app's Preferences cards (dialogs/preferences.rs `preferences_body`) as Settings
/// categories, in its order: General & Interface, Appearance, Documents and view, Comment,
/// Fill & Sign, JavaScript. Values apply as they change (upstream has only OK).
@MainActor
enum DialogsSettings {
    static func register() {
        let pages: [(String, String, String, () -> AnyView)] = [
            ("general", String(localized: "General & Interface"), "settings", { AnyView(GeneralPrefsPage()) }),
            ("appearance", String(localized: "Appearance"), "sun", { AnyView(AppearancePrefsPage()) }),
            ("documents", String(localized: "Documents and view"), "file-text", { AnyView(DocumentsPrefsPage()) }),
            ("comment", String(localized: "Comment"), "message-square-text", { AnyView(CommentPrefsPage()) }),
            ("fillsign", String(localized: "Fill & Sign"), "pen-tool", { AnyView(FillSignPrefsPage()) }),
            ("javascript", "JavaScript", "code-xml", { AnyView(JavaScriptPrefsPage()) }),
        ]
        // The shell's own General page goes; its two settings are on these pages.
        SettingsRegistry.categories.removeAll { $0.id == "general" }
        for (id, title, icon, page) in pages {
            SettingsRegistry.add(SettingsCategory(id: id, title: title, symbol: Symbols.name(for: icon), keywords: Preferences.searchWords[id] ?? [], settings: Preferences.settingTitles[id] ?? [])) {
                page()
            }
        }
        #if DEBUG
        // Screenshot automation: `--settings-page <id>` shows that page in the first slot.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--settings-page"), args.indices.contains(i + 1), let page = SettingsRegistry.pages[args[i + 1]] {
            SettingsRegistry.pages["general"] = page
        }
        #endif
    }
}

/// A secondary explanation under a setting (upstream `label_secondary`), searchable.
struct PrefNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { SearchLabel(verbatim: text, secondary: true) }
}

/// The page frame: a grouped native form that starts the services the settings drive. When the
/// Settings search text changes it scrolls to the first matching label (upstream scrolls the
/// first match to the centre once per new search).
struct PrefsForm<Content: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(\.settingsSearchQuery) private var query
    @Environment(\.settingsScrollTarget) private var target
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder var content: Content
    @State private var matches: [SettingsMatch] = []
    @State private var scrolledFor = ""

    var body: some View {
        ScrollViewReader { proxy in
            Form { content }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                // The first group sits just under the page title, reading as one page.
                .contentMargins(.top, -12, for: .scrollContent)
                .onPreferenceChange(SettingsMatchesKey.self) { new in
                    matches = new
                    scrollToFirst(proxy)
                }
                .onChange(of: query) { _, _ in scrollToFirst(proxy) }
                .onChange(of: target) { _, id in scrollToTarget(id, proxy) }
                .onAppear {
                    DialogsServices.shared.startSoon(model)
                    scrolledFor = ""
                    scrollToFirst(proxy)
                    scrollToTarget(target, proxy)
                }
        }
    }

    /// A setting picked from the search results: scroll it to the centre.
    private func scrollToTarget(_ id: String?, _ proxy: ScrollViewProxy) {
        guard let id else { return }
        Task { @MainActor in
            // After the page's rows exist.
            try? await Task.sleep(for: .milliseconds(30))
            withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { proxy.scrollTo(id, anchor: .center) }
            scrolledFor = query.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func scrollToFirst(_ proxy: ScrollViewProxy) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { scrolledFor = ""; return }
        guard q != scrolledFor, let first = matches.first else { return }
        scrolledFor = q
        withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { proxy.scrollTo(first.id, anchor: .center) }
    }
}

struct GeneralPrefsPage: View {
    @Environment(AppModel.self) private var model
    @Bindable private var p = Preferences.shared

    var body: some View {
        @Bindable var model = model
        PrefsForm {
            Section {
                LabeledContent {
                    Button("Show Welcome Tour") { MaclovingOnboarding.show(pages: OnboardingContent.pages) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Welcome to Maestro PDF")
                        SearchLabel("The first-run tour, also in Help › Welcome to Maestro PDF.", secondary: true)
                    }
                }
            }
            Section {
                Picker(selection: $p.toolsSide) {
                    ForEach(SideChoice.allCases) { Text($0.title).tag($0) }
                } label: {
                    SearchLabel("Tools panel side", options: SideChoice.allCases.map(\.title))
                }
                .pickerStyle(.segmented)
                Picker(selection: $p.railSide) {
                    ForEach(SideChoice.allCases) { Text($0.title).tag($0) }
                } label: {
                    SearchLabel("Navigation rail side", options: SideChoice.allCases.map(\.title))
                }
                .pickerStyle(.segmented)
                Picker(selection: $p.animationEffects) {
                    ForEach(AnimationEffects.allCases) { Text($0.title).tag($0) }
                } label: {
                    SearchLabel("Animation effects", options: AnimationEffects.allCases.map(\.title))
                }
                .pickerStyle(.menu)
            }
            Section {
                Toggle(isOn: $p.reopenLastSession) { SearchLabel("Reopen the files that were open when Maestro PDF last closed") }
                // Documents and view ▸ Always use my default… skips the restore (DialogsServices.opened).
                Toggle(isOn: $p.restoreLastView) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Restore the last view (page, zoom and page display) when a document is opened again")
                        if p.alwaysDefaultView {
                            SearchLabel("Off while Documents and view ▸ Always use my default zoom and page layout is on.", secondary: true)
                        }
                    }
                }
                .disabled(p.alwaysDefaultView)
                Toggle(isOn: $p.reloadChangedFiles) { SearchLabel("Reload documents when their files change on disk") }
                Toggle(isOn: $p.showSecuredNotice) { SearchLabel("Show a notice when a document is secured") }
            }
            Section {
                LabeledContent {
                    HStack(spacing: 6) {
                        TextField("Recent files to keep", value: Binding(get: { model.recentLimit }, set: { model.recentLimit = min(max($0, 0), 50) }), format: .number)
                            .labelsHidden().frame(width: 44).multilineTextAlignment(.trailing)
                        Stepper("Recent files to keep", value: $model.recentLimit, in: 0...50).labelsHidden()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Recent files to keep")
                        SearchLabel("Lowering this forgets the oldest files. At 0 there is no list.", secondary: true)
                    }
                }
            }
        }
    }
}

struct AppearancePrefsPage: View {
    @Environment(AppModel.self) private var model
    @Bindable private var p = Preferences.shared

    var body: some View {
        @Bindable var model = model
        PrefsForm {
            Section {
                Toggle(isOn: $p.showPageEdgeShadows) { SearchLabel("Show page edge shadows") }
                Toggle(isOn: $p.darkPages) { SearchLabel("Dark pages in dark mode") }
                    .help(String(localized: "Shows pages with inverted colours while the app is dark, for reading at night. The file doesn’t change."))
            }
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    SearchLabel("Appearance mode", options: ThemePreference.allCases.map(\.title))
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(ThemePreference.allCases) { theme in
                            ThemeCard(theme: theme, selected: model.theme == theme) { model.theme = theme }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text("Appearance mode"))
                }
                .padding(.vertical, 4)
                Toggle(isOn: $p.highlightFields) { SearchLabel("Highlight fields") }
            } header: {
                SearchLabel("Theme", anchor: SearchLabel.scrollID(String(localized: "Appearance mode")))
            }
            Section {
                ReadingColoursControls()
            } header: {
                SearchLabel("Reading colours", options: ReadingPreset.presets.map(\.title), anchor: ReadingColoursControls.presetsID)
            } footer: {
                PrefNote(String(localized: "Colours are remapped while rendering; the document itself never changes."))
            }
        }
    }
}

/// A theme card with a miniature window preview; a click picks the theme.
/// One appearance choice, as macOS shows them: a miniature window (Auto is half light, half dark),
/// the name below, and an accent ring around the chosen one.
struct ThemeCard: View {
    let theme: ThemePreference
    let selected: Bool
    let action: () -> Void

    private let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                miniature
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Palette.separator))
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Palette.accent : .clear, lineWidth: 3))
                Text(theme.title)
                    .font(selected ? Typography.bodyEmphasis : Typography.body)
                    .foregroundStyle(selected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(theme.title))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var miniature: some View {
        switch theme {
        case .light: window(.light)
        case .dark: window(.dark)
        case .system:
            // Light at the top left, dark at the bottom right, split on the diagonal.
            window(.light).overlay(window(.dark).mask(DiagonalHalf()))
        }
    }

    /// The window in one appearance: tab strip, panel, page.
    private func window(_ scheme: ColorScheme) -> some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: .windowBackgroundColor)
            VStack(spacing: 0) {
                Color(nsColor: .controlBackgroundColor).frame(height: 10)
                HStack(spacing: 0) {
                    Color(nsColor: .controlBackgroundColor).opacity(0.6).frame(width: 30)
                    ZStack {
                        Color(nsColor: .underPageBackgroundColor)
                        RoundedRectangle(cornerRadius: 1, style: .continuous).fill(.white).frame(width: 32, height: 42).shadow(radius: 1)
                    }
                }
            }
        }
        .frame(height: 70)
        .environment(\.colorScheme, scheme)
    }
}

/// The lower-right half of a rectangle, cut on the diagonal.
private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

struct ReadingColoursControls: View {
    @Bindable private var p = Preferences.shared
    @Environment(\.settingsSearchQuery) private var query
    @State private var showCustom = Preferences.shared.readingPreset == .custom

    /// The preset row's scroll id (the section header's matches scroll here).
    static let presetsID = "setting:reading-presets"

    /// The labels inside Custom: a search that finds one opens it, so the match shows.
    static let customLabels = [
        String(localized: "Custom"), String(localized: "Text"), String(localized: "Page background"),
        String(localized: "Only change the colour of black text or line art"), String(localized: "Change the colour of line art as well as text"),
    ]

    private func revealMatches() {
        if SettingsSearch.count(query, in: Array(Self.customLabels.dropFirst())) > 0 { showCustom = true }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(ReadingPreset.presets) { preset in
                let (text, background) = preset.colors
                let selected = p.readingPreset == preset
                Button {
                    p.readingPreset = preset
                    DialogsServices.shared.applyReadingColors()
                } label: {
                    VStack(spacing: 4) {
                        Text("Aa").font(.system(size: 20)).foregroundStyle(Color(rgb: text))
                            .frame(width: 70, height: 40)
                            .background(Color(rgb: background), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(selected ? Palette.accent : Palette.separator, lineWidth: selected ? 2 : 1))
                        SearchOption(verbatim: preset.title).font(Typography.secondary).lineLimit(2).multilineTextAlignment(.center).frame(width: 74)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .id(Self.presetsID)
        if let colors = p.readingColors {
            VStack(alignment: .leading, spacing: 4) {
                Text("Reading colours").font(Typography.title)
                Text("Colours are remapped while rendering; the document itself never changes.")
            }
            .foregroundStyle(Color(rgb: colors.text))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(rgb: colors.background), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Text("Original")
        }
        DisclosureGroup(isExpanded: $showCustom) {
            HStack(spacing: 16) {
                ColorPicker(selection: colorBinding(\.readingText), supportsOpacity: false) { SearchLabel("Text") }
                ColorPicker(selection: colorBinding(\.readingBackground), supportsOpacity: false) { SearchLabel("Page background") }
            }
            Toggle(isOn: flagBinding(\.readingOnlyBlack)) { SearchLabel("Only change the colour of black text or line art") }
            Toggle(isOn: flagBinding(\.readingLineArt)) { SearchLabel("Change the colour of line art as well as text") }
        } label: {
            SearchLabel("Custom")
        }
        .onAppear(perform: revealMatches)
        .onChange(of: query) { _, _ in revealMatches() }
    }

    /// Editing a custom colour switches to Custom, starting from the shown preset.
    private func startCustom() {
        guard p.readingPreset != .custom else { return }
        let (text, background) = p.readingPreset == .off ? ReadingPreset.blackOnWhite.colors : p.readingPreset.colors
        p.readingText = text
        p.readingBackground = background
        if p.readingPreset != .off { p.readingOnlyBlack = false; p.readingLineArt = true }
        p.readingPreset = .custom
    }

    private func colorBinding(_ key: ReferenceWritableKeyPath<Preferences, UInt32>) -> Binding<Color> {
        Binding(
            get: { Color(rgb: p.readingPreset == .custom ? p[keyPath: key] : (key == \.readingText ? (p.readingPreset == .off ? 0 : p.readingPreset.colors.0) : (p.readingPreset == .off ? 0xFFFFFF : p.readingPreset.colors.1))) },
            set: { color in
                startCustom()
                p[keyPath: key] = color.rgbValue
                DialogsServices.shared.applyReadingColors()
            })
    }

    private func flagBinding(_ key: ReferenceWritableKeyPath<Preferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { p.readingPreset == .custom ? p[keyPath: key] : (key == \.readingLineArt) },
            set: { on in
                startCustom()
                p[keyPath: key] = on
                DialogsServices.shared.applyReadingColors()
            })
    }
}

struct DocumentsPrefsPage: View {
    @Bindable private var p = Preferences.shared

    var body: some View {
        PrefsForm {
            Section {
                Picker(selection: $p.defaultMode) {
                    ForEach([WorkspaceMode.allTools, .read, .edit, .convert, .sign]) { Text($0.title).tag($0) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Default workspace mode", options: [WorkspaceMode.allTools, .read, .edit, .convert, .sign].map(\.title))
                        SearchLabel("Used when opening PDFs. An explicit launch or control mode takes precedence for the session.", secondary: true)
                    }
                }
            }
            Section {
                Picker(selection: $p.defaultDisplay) {
                    ForEach(DefaultPageDisplay.allCases) { Text($0.title).tag($0) }
                } label: {
                    SearchLabel("Default page display", options: DefaultPageDisplay.allCases.map(\.title))
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $p.defaultContinuous) { SearchLabel("Continuous scrolling") }
                Toggle(isOn: $p.defaultPageGaps) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Show gaps between pages")
                        SearchLabel("Hide gaps to join page edges. Margins inside the PDF remain unchanged.", secondary: true)
                    }
                }
            }
            Section {
                Picker(selection: $p.defaultZoom) {
                    ForEach(DefaultZoom.allCases) { Text($0.title).tag($0) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Default zoom", options: DefaultZoom.allCases.map(\.title))
                        SearchLabel("Used when a PDF doesn't ask for a layout or zoom. Continuous scrolling never snaps between pages.", secondary: true)
                    }
                }
                .pickerStyle(.menu)
                LabeledContent {
                    HStack(spacing: 4) {
                        TextField("Custom", value: Binding(get: { p.defaultZoomPercent }, set: { p.defaultZoomPercent = min(max($0, 8), 6400); p.defaultZoom = .custom }), format: .number.precision(.fractionLength(0)))
                            .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                        Text("%").foregroundStyle(.secondary)
                    }
                } label: {
                    SearchLabel("Custom")
                }
                Toggle(isOn: $p.alwaysDefaultView) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Always use my default zoom and page layout")
                        SearchLabel("Documents open with these defaults, not their last view.", secondary: true)
                    }
                }
            }
            Section {
                Picker(selection: $p.units) {
                    ForEach(MeasureUnit.allCases) { Text($0.label).tag($0) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Units", options: MeasureUnit.allCases.map(\.label))
                        SearchLabel("For page sizes and margins.", secondary: true)
                    }
                }
                .pickerStyle(.menu)
            }
            Section {
                Picker(selection: $p.scrollSpeed) {
                    ForEach(ScrollSpeed.allCases) { Text($0.title).tag($0) }
                } label: {
                    SearchLabel("Scroll speed (mouse wheel and arrow keys)", options: ScrollSpeed.allCases.map(\.title))
                }
                .pickerStyle(.menu)
                Toggle(isOn: $p.invertMiddleDrag) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Invert middle-button drag")
                        SearchLabel("Panning or auto-scrolling with the middle (wheel) button moves the page the other way.", secondary: true)
                    }
                }
            }
        }
    }
}

struct CommentPrefsPage: View {
    @Bindable private var p = Preferences.shared

    var body: some View {
        PrefsForm {
            Section {
                TextField(text: Binding(get: { p.author }, set: { p.author = String($0.prefix(Preferences.maxAuthorChars)) })) {
                    SearchLabel("Name on new comments")
                }
                Toggle(isOn: $p.hideEmptyHighlightHover) { SearchLabel("Hide hover previews for highlights without comment text") }
            }
        }
    }
}

struct FillSignPrefsPage: View {
    @Environment(AppModel.self) private var model
    @Bindable private var p = Preferences.shared
    @State private var pattern = Preferences.shared.dateFormat
    @State private var patternError: String?

    private let presets = dateFormatPresets()
    private let languages = dateLanguages()

    /// The interface language's date names, when the engine has them (else English).
    private var interfaceLanguage: DateLanguageInfo {
        let code = Locale.current.language.languageCode?.identifier ?? "en"
        return languages.first { $0.code == code } ?? languages.first { $0.code == "en" } ?? DateLanguageInfo(code: "en", name: "English")
    }

    private var language: String { p.dateLanguage ?? interfaceLanguage.code }

    private func sample(_ format: String) -> String {
        "\((try? model.engine.todayText(format: format, language: language)) ?? "")   \(format)"
    }

    var body: some View {
        PrefsForm {
            Section {
                Toggle(isOn: $p.flattenFillSign) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Flatten Fill & Sign when saving")
                        SearchLabel("Text, marks and signatures become part of the page. Other comments stay editable.", secondary: true)
                    }
                }
            }
            Section {
                Picker(selection: Binding(get: { presets.contains(p.dateFormat) ? p.dateFormat : "" }, set: { setFormat($0) })) {
                    ForEach(presets, id: \.self) { Text(sample($0)).tag($0) }
                    if !presets.contains(p.dateFormat) { Text("Custom").tag("") }
                } label: {
                    SearchLabel("Fill & Sign dates")
                }
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextField("Pattern", text: $pattern).labelsHidden().frame(width: 160)
                            .onChange(of: pattern) { _, new in setFormat(new, typing: true) }
                        if let patternError {
                            Text(patternError).font(Typography.secondary).foregroundStyle(Palette.danger)
                        } else {
                            Text("Today: \((try? model.engine.todayText(format: pattern, language: language)) ?? "")").font(Typography.secondary).foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    SearchLabel("Pattern")
                }
                let bad = dateUnwritable(text: (try? model.engine.todayText(format: nil, language: language)) ?? "")
                if !bad.isEmpty {
                    Text("\(bad) can't be written into the PDF yet: Fill & Sign text is Western European only. Pick a numeric format such as dd.mm.yyyy.")
                        .font(Typography.secondary).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
                }
                Picker(selection: Binding(get: { p.dateLanguage ?? "" }, set: { setLanguage($0.isEmpty ? nil : $0) })) {
                    Text("Same as interface (\(interfaceLanguage.name))").tag("")
                    ForEach(languages, id: \.code) { Text($0.name).tag($0.code) }
                } label: {
                    SearchLabel("Language", options: [String(localized: "Same as interface (\(interfaceLanguage.name))")])
                }
            } header: {
                SearchLabel("Date format", anchor: SearchLabel.scrollID(String(localized: "Fill & Sign dates")))
            } footer: {
                PrefNote(String(localized: "yyyy or yy year · m or mm month · mmm or mmmm month name · d or dd day · ddd or dddd weekday. H, h, M, s and t are time letters and can't be used on their own: put \\ before a letter to show it as is."))
            }
        }
    }

    private func setFormat(_ format: String, typing: Bool = false) {
        guard !format.isEmpty else { return }
        do {
            try model.engine.setDateFormat(format: format)
            p.dateFormat = (try? model.engine.dateFormat()) ?? format
            patternError = nil
            if !typing { pattern = p.dateFormat }
        } catch {
            patternError = error.localizedDescription.prefix(1).uppercased() + error.localizedDescription.dropFirst()
        }
    }

    private func setLanguage(_ code: String?) {
        guard (try? model.engine.setDateLanguage(code: code)) != nil else { return }
        p.dateLanguage = code
    }
}

struct JavaScriptPrefsPage: View {
    @Environment(AppModel.self) private var model
    @Bindable private var p = Preferences.shared

    var body: some View {
        PrefsForm {
            Section {
                Toggle(isOn: Binding(get: { p.javascript }, set: { on in
                    p.javascript = on
                    try? model.engine.setJavascriptEnabled(on: on)
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        SearchLabel("Enable Acrobat JavaScript")
                        SearchLabel("Scripts run in a sandbox without file or network access. A script that asks to open a web page needs your permission first. With JavaScript off, Acrobat's standard format, validate and calculate functions still work.", secondary: true)
                    }
                }
            }
        }
    }
}
