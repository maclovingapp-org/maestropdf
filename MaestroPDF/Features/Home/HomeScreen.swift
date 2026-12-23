import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Recommended tools on Home, in the upstream app's order (`home.rs` `RECOMMENDED`); pinned ones are
/// left out here because they show under Pinned Tools.
let homeRecommendedTools = ["organize", "comment", "form", "edit", "protect"]

/// Lays its children out in rows, wrapping at the available width (egui `horizontal_wrapped`).
struct HomeWrapLayout: Layout {
    var spacing: CGFloat = 14
    var lineSpacing: CGFloat = 14

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.items.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

/// The Home tab (upstream `home.rs`): welcome, recommended tools with Open file, pinned tools,
/// pinned folders, recent files and the privacy note. The upstream community card is removed
/// branding.
struct HomeScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                EmojiHeading("Welcome to Maestro PDF", emoji: "👋", font: Typography.hero)
                Text("Read, mark up, fill, sign and organize PDFs on your Mac.")
                    .font(Typography.body).foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .padding(.bottom, 14)
                if !model.lastSession.isEmpty && model.tabs.isEmpty {
                    LastSessionBar().padding(.bottom, 14)
                }
                recommended
                pinned.padding(.top, 26)
                FoldersSection().padding(.top, 26)
                // Preferences can turn the list off.
                if model.recentLimit > 0 {
                    RecentSection().padding(.top, 26)
                }
                SectionHeading(title: String(localized: "Privacy")).padding(.top, 20)
                Text("Maestro PDF works offline. No telemetry, no account, and no cloud processing unless you add a provider.")
                    .font(Typography.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            // Content stops at a readable width on wide windows (R05, owner decision 2026-11-08)
            // and sits centred between the tools panel and the right edge (owner, 2026-11-11).
            .frame(maxWidth: Metrics.readableContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        // The same plain colour as the rise under the current mode, so the two read as one piece.
        .background(Palette.window)
        .onAppear {
            model.home.refreshFolders(model.pinnedFolders, force: true)
            Self.debugCombine(model)
        }
    }

    @MainActor private static var debugDone = false

    /// DEBUG automation: `--combine <path>… [--combine-view list|grid]` opens the Combine files
    /// tab with those files at launch (screenshots, tests).
    @MainActor private static func debugCombine(_ model: AppModel) {
        #if DEBUG
        guard !debugDone else { return }
        debugDone = true
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--combine") else { return }
        let paths = args[(i + 1)...].prefix { !$0.hasPrefix("-") }
        let store = model.home.combine
        store.bind(model)
        if let v = args.firstIndex(of: "--combine-view"), args.indices.contains(v + 1), let mode = CombineViewMode(rawValue: args[v + 1]) {
            store.viewMode = mode
        }
        store.add(paths: Array(paths))
        // `--combine-expand` spreads every file into its pages; `--combine-zoom <x>` sizes the
        // cards; `--combine-unlock` opens Unlock… on the first protected file.
        if args.contains("--combine-expand") { store.expandAll(true) }
        if let z = args.firstIndex(of: "--combine-zoom"), args.indices.contains(z + 1), let zoom = Double(args[z + 1]) { store.zoom = zoom }
        if args.contains("--combine-unlock"), let locked = store.rows.first(where: { $0.lock != nil }) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                store.askPassword(for: locked.id, from: store.viewMode == .grid ? .card(locked.id) : .row(locked.id))
            }
        }
        #endif
    }

    private var recommended: some View {
        VStack(alignment: .leading, spacing: 10) {
            EmojiHeading("Recommended tools", emoji: "✨")
            HomeWrapLayout {
                ForEach(homeRecommendedTools.filter { !model.isToolPinned($0) }, id: \.self) { id in
                    if let g = model.group(id) { HomeToolCard(group: g, allowUnpin: false) }
                }
                // Merge PDFs is always one click from Home: here, or in Pinned Tools when pinned.
                if !model.isToolPinned("combine") {
                    QuickActionCard(symbol: Symbols.name(for: "files"), title: String(localized: "Merge PDFs"),
                                    help: String(localized: "Merge PDFs and other files into one PDF (⇧⌘M). Drop PDFs here to merge them."),
                                    pastel: .lilac, onDrop: { model.mergeFiles($0) }) { model.run("page.combine") }
                }
                // Common jobs that start from a file: choose a PDF and land in the tool.
                QuickActionCard(symbol: Symbols.name(for: "scissors"), title: String(localized: "Split PDF"),
                                help: String(localized: "Choose a PDF to split into several files, or drop one here"),
                                pastel: .yellow, onDrop: { model.dropOnQuickAction($0) { $0.run("page.split") } }) { model.splitFromHome() }
                if !model.isToolPinned("compress") {
                    QuickActionCard(symbol: Symbols.name(for: "file-down"), title: String(localized: "Compress PDF"),
                                    help: String(localized: "Choose a PDF to make smaller, or drop one here"),
                                    pastel: .mint, onDrop: { model.dropOnQuickAction($0) { $0.run("optimize.reduce") } }) { model.compressFromHome() }
                }
                if !model.isToolPinned("fill_sign") {
                    QuickActionCard(symbol: Symbols.name(for: "signature"), title: String(localized: "Sign PDF"),
                                    help: String(localized: "Choose a PDF and place your signature, or drop one here"),
                                    pastel: .pink, onDrop: { model.dropOnQuickAction($0) { $0.startSigning() } }) { model.signFromHome() }
                }
                QuickActionCard(symbol: "folder", title: String(localized: "Open File"),
                                help: String(localized: "Open a PDF (⌘O)"), isDashed: true) { model.openDialog() }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panelFill, in: RoundedRectangle(cornerRadius: Metrics.cardRadius + 4, style: .continuous))
    }

    private var pinned: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: String(localized: "Pinned Tools"), emoji: "📌") {
                Button { model.activeDialog = HomeDialogs.pinTools } label: {
                    Label("Pin a tool…", icon: Symbols.name(for: "pin"))
                }
                .buttonStyle(.pill)
                .controlSize(.small)
            }
            if model.pinnedTools.isEmpty {
                Text("Pin your favorite tools here for quick access.")
                    .font(Typography.body).foregroundStyle(.secondary)
            } else {
                HomeWrapLayout {
                    ForEach(model.pinnedTools, id: \.self) { id in
                        if let g = model.group(id) { HomeToolCard(group: g, allowUnpin: true) }
                    }
                }
                .padding(.top, 6)
            }
        }
    }
}

/// A large heading followed by an emoji, which VoiceOver skips.
struct EmojiHeading: View {
    let title: String
    let emoji: String
    var font = Typography.title

    init(_ title: String, emoji: String, font: Font = Typography.title) {
        self.title = title
        self.emoji = emoji
        self.font = font
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).accessibilityAddTraits(.isHeader)
            Text(verbatim: emoji).accessibilityHidden(true)
        }
        .font(font)
    }
}

/// A Home section heading with an action on the right.
struct HomeSectionHeader<Trailing: View>: View {
    let title: String
    let emoji: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            EmojiHeading(title, emoji: emoji)
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// A soft neutral shadow under a card while the pointer is over it (upstream `card_lift`).
private struct CardLift: ViewModifier {
    let isHovered: Bool
    func body(content: Content) -> some View {
        content.shadow(color: .black.opacity(isHovered ? 0.16 : 0), radius: 10, y: 4)
    }
}

/// Size and shape shared by Home's cards.
private enum HomeCard {
    static let height: CGFloat = 142
    static let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
}

/// A tool card (`home.rs` `tool_card`) in its family's pastel: icon and title, the first three tools
/// of its first section in a lighter box, and "Use now"; pinned cards have an unpin button.
struct HomeToolCard: View {
    @Environment(AppModel.self) private var model
    let group: ToolGroupInfo
    let allowUnpin: Bool
    @State private var isHovered = false

    private var blurb: String {
        group.sections.first.map { $0.items.prefix(3).map(\.label).joined(separator: " · ") } ?? ""
    }

    private var pastel: Pastel { .hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue) }

    var body: some View {
        Button { model.selectTool(group.id) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(icon: Symbols.name(for: group.icon))
                        .font(.system(size: 14))
                        .frame(width: 26, height: 26)
                        .background(.white, in: Circle())
                    Text(group.label).font(Typography.bodyEmphasis).lineLimit(1)
                    Spacer(minLength: 0)
                }
                // Clear the unpin button (22 pt, 8 pt from the corner) and no more, so titles such as
                // "Organize pages" fit.
                .padding(.trailing, allowUnpin ? 20 : 0)
                Text(blurb)
                    .font(Typography.secondary).foregroundStyle(.black.opacity(0.72))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background {
                        let well = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        well.fill(pastel.inner.opacity(0.8)).overlay { LitEdge(shape: well) }
                    }
                Text("Use now").font(Typography.secondaryEmphasis)
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .background(.white.opacity(isHovered ? 1 : 0.75), in: Capsule())
            }
            .padding(10)
            .frame(width: 190, height: HomeCard.height, alignment: .topLeading)
            .pastel(pastel, in: HomeCard.shape)
            .contentShape(HomeCard.shape)
            .modifier(CardLift(isHovered: isHovered))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if allowUnpin {
                IconButton("xmark", help: "Unpin from Home", size: 22, symbolSize: 11) { model.unpinTool(group.id) }
                    .accessibilityLabel("Unpin tool")
                    .environment(\.colorScheme, .light)
                    .padding(8)
            }
        }
        .trackingHover($isHovered)
        .animation(Motion.hover, value: isHovered)
        .help("\(group.label)\n\(blurb)")
        .accessibilityLabel(group.label)
        .accessibilityHint(blurb)
    }
}

/// The action cards beside the recommended tools: Merge, Split, Compress, Sign and Open file.
struct QuickActionCard: View {
    let symbol: String
    let title: String
    let help: String
    var pastel: Pastel = .cyan
    /// A dashed outline instead of a filled card (Open File, which starts empty).
    var isDashed = false
    /// Files dropped on the card (PDFs only); nil when the card takes no drops.
    var onDrop: (([URL]) -> Void)? = nil
    let action: () -> Void
    @State private var isHovered = false
    @State private var dropTargeted = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                if isDashed {
                    Image(icon: symbol).font(.system(size: 20)).foregroundStyle(.secondary)
                        .frame(width: 46, height: 46)
                        .background(Palette.field, in: Circle())
                } else {
                    PastelIcon(symbol: symbol, pastel: pastel, size: 46)
                }
                Text(title).font(Typography.bodyEmphasis)
            }
            .frame(width: 170, height: HomeCard.height)
            .background(isDashed ? (isHovered ? Palette.hover : .clear) : Palette.content, in: HomeCard.shape)
            .overlay {
                if dropTargeted {
                    HomeCard.shape.strokeBorder(Palette.accent, lineWidth: 2)
                } else if isDashed {
                    HomeCard.shape.strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [5, 5]))
                }
            }
            .contentShape(HomeCard.shape)
            .modifier(CardLift(isHovered: isHovered && !isDashed))
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        // Only PDFs light the card up; anything else isn't taken.
        .onDrop(of: [.fileURL], delegate: PDFCardDrop(enabled: onDrop != nil, targeted: $dropTargeted) { onDrop?($0) })
        .animation(Motion.hover, value: isHovered)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
    }
}

/// "Reopen 3 documents from last time": the files open when the app last quit.
struct LastSessionBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let count = model.lastSession.count
        NoticeBar(symbol: "clock.arrow.circlepath",
                  message: count == 1 ? String(localized: "Continue with \(model.lastSession[0].lastPathComponent) from last time.")
                                      : String(localized: "Reopen \(count) documents from last time: \(Self.names(model.lastSession))."),
                  onDismiss: { model.lastSession = [] }) {
            PillButton(title: count == 1 ? String(localized: "Open") : String(localized: "Reopen all"), isPrimary: true) {
                model.reopenLastSession()
            }
        }
    }
}

extension LastSessionBar {
    /// The first three names, then "N more", as a list in the user's language.
    static func names(_ urls: [URL]) -> String {
        var items = urls.prefix(3).map(\.lastPathComponent)
        if urls.count > 3 { items.append(String(localized: "\(urls.count - 3) more")) }
        return items.formatted(.list(type: .and))
    }
}

/// Space over a Recent row opens Quick Look (as in Finder). Text fields keep their spaces.
@MainActor
final class RecentSpaceMonitor {
    private var monitor: Any?

    func install(_ model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model, event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
                  !(NSApp.keyWindow?.firstResponder is NSTextView), model.activeTabID == nil else { return event }
            if model.quickLookURL != nil {
                model.quickLookURL = nil
                return nil
            }
            guard let url = model.hoveredRecent, FileManager.default.fileExists(atPath: url.path) else { return event }
            model.quickLookURL = url
            return nil
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Dropping on a Home quick action card: valid only for PDFs, which are handed over in drop order.
struct PDFCardDrop: DropDelegate {
    let enabled: Bool
    @Binding var targeted: Bool
    let perform: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: [.pdf]) }
    func dropEntered(info: DropInfo) { targeted = validateDrop(info: info) }
    func dropExited(info: DropInfo) { targeted = false }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        guard validateDrop(info: info) else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        let found = OrderedURLs(count: providers.count)
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                found.set(index, url)
                group.leave()
            }
        }
        let perform = perform
        group.notify(queue: .main) {
            let pdfs = found.urls.filter { $0.pathExtension.lowercased() == "pdf" }
            if !pdfs.isEmpty { MainActor.assumeIsolated { perform(pdfs) } }
        }
        return true
    }
}

/// URLs loaded on background queues, kept in their original order.
final class OrderedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [URL?]
    init(count: Int) { slots = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ url: URL?) { lock.withLock { slots[index] = url } }
    var urls: [URL] { lock.withLock { slots.compactMap { $0 } } }
}

/// A Recent file's right-click menu.
struct RecentFileMenu: View {
    @Environment(AppModel.self) private var model
    let file: RecentFile

    var body: some View {
        let url = URL(fileURLWithPath: file.path)
        let exists = FileManager.default.fileExists(atPath: file.path)
        Button("Open") { model.openRecent(path: file.path) }
            .disabled(!exists)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            .disabled(!exists)
        Button("Quick Look") { model.quickLookURL = url }
            .disabled(!exists)
        Divider()
        Button("Merge with Other Files…") { model.mergeStarting(with: url) }
            .disabled(!exists)
        Button("Split PDF…") { model.open(url: url) { $0.run("page.split") } }
            .disabled(!exists)
        Button("Compress PDF…") { model.open(url: url) { $0.run("optimize.reduce") } }
            .disabled(!exists)
        Button("Sign PDF…") { model.open(url: url) { $0.startSigning() } }
            .disabled(!exists)
        Divider()
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(file.path, forType: .string)
        }
        Button("Remove from Recent") { model.removeRecent(file) }
    }
}

/// Recent files (`home.rs` 191-266): open, remove one, clear all.
struct RecentSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        list
            // Quick Look: from a row's menu, or Space while the pointer is over a row.
            .quickLookPreview($model.quickLookURL)
            .onAppear { spaceMonitor.install(model) }
            .onDisappear { spaceMonitor.remove() }
    }

    @State private var spaceMonitor = RecentSpaceMonitor()

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomeSectionHeader(title: String(localized: "Recent"), emoji: "🕰️") {
                if !model.recentFiles.isEmpty {
                    Button { model.run("file.clear_recent") } label: {
                        Label("Clear", icon: Symbols.name(for: "trash-2"))
                    }
                    .buttonStyle(.pill)
                .controlSize(.small)
                    .help("Clear Recent Files")
                    .accessibilityLabel("Clear Recent Files")
                }
            }
            .padding(.bottom, 8)
            if model.recentFiles.isEmpty {
                Text("Files you open in Maestro PDF appear here. Drop a PDF anywhere to open it.")
                    .font(Typography.body).foregroundStyle(.secondary)
            }
            ForEach(model.recentFiles.prefix(max(model.recentLimit, 0))) { file in
                RecentRow(file: file)
            }
        }
    }
}

struct RecentRow: View {
    @Environment(AppModel.self) private var model
    let file: RecentFile
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 12) {
            PastelIcon(symbol: Symbols.name(for: "file-text"), pastel: .sky, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle)
                Text(file.path).font(Typography.secondary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 16)
            Text("\(HomeFormat.pages(file.pages))  ·  \(HomeFormat.size(file.size))")
                .font(Typography.secondary).foregroundStyle(.secondary)
                .fixedSize()
            ZStack {
                if isHovered {
                    IconButton("xmark", help: "Remove from Recent", size: 28, symbolSize: 12) { model.removeRecent(file) }
                        .accessibilityLabel("Remove \(file.name) from Recent")
                }
            }
            .frame(width: 28, height: 28)
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 50)
        .background(isHovered || isFocused ? Palette.hover.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                    .strokeBorder(Palette.accent, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onTapGesture { model.openRecent(path: file.path) }
        // Keyboard: Tab reaches the row (with keyboard navigation on); Return opens it, Space shows
        // it in Quick Look, Delete removes it from the list.
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.return) { model.openRecent(path: file.path); return .handled }
        .onKeyPress(.space) {
            model.quickLookURL = model.quickLookURL == nil ? URL(fileURLWithPath: file.path) : nil
            return .handled
        }
        .onKeyPress(.delete) { model.removeRecent(file); return .handled }
        // Assistive input (VoiceOver, Switch Control) activates it like a click.
        .accessibilityAction { model.openRecent(path: file.path) }
        .trackingHover($isHovered)
        .help(file.path)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.openRecent(path: file.path) }
        .accessibilityAction(named: "Remove from Recent") { model.removeRecent(file) }
        .accessibilityAction(named: "Quick Look") { model.quickLookURL = URL(fileURLWithPath: file.path) }
        .contextMenu { RecentFileMenu(file: file) }
        .onChange(of: isHovered) { _, hovered in
            if hovered { model.hoveredRecent = URL(fileURLWithPath: file.path) }
            else if model.hoveredRecent?.path == file.path { model.hoveredRecent = nil }
        }
    }
}
