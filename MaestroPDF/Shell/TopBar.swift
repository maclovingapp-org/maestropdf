import SwiftUI

/// The window's single top bar (owner decision 2026-11-11, proposal A): the document tab strip and
/// the mode bar merged into one row on the window's black frame (the owner's 2026-12-19 look). Left,
/// Home, the open documents and + Open; centre, the modes; right, Find, the document actions and
/// the app controls. Its empty space moves the window.
struct TopBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var barWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: Metrics.barSpacing) {
            Color.clear.frame(width: Metrics.trafficLightsInset - Metrics.barSpacing)
            tabsGroup
                .frame(maxWidth: .infinity, alignment: .leading)
            modes
                .layoutPriority(2)
            HStack(spacing: Metrics.barSpacing) {
                Spacer(minLength: 0)
                searchButton
                documentActions
                appControls
            }
            // Both sides share the spare width equally, which keeps the modes centred.
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.trailing, Metrics.barInset)
        .frame(height: Metrics.topBarHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        // The bar is black in both appearances, so its controls always draw with dark-mode colours.
        .environment(\.colorScheme, .dark)
        .background { WindowDragArea() }
        .background { TitlebarToolbar() }
    }

    // MARK: Left: Home, documents, Open

    private var tabsGroup: some View {
        HStack(spacing: 2) {
            IconButton("house", help: "Home", size: Metrics.tabHeight, isSelected: model.activeTabID == nil && !model.showingCombine) {
                model.activate(nil)
            }
            ScrollViewReader { reader in
                EdgeFadeScrollView(hugsContent: true) {
                    HStack(spacing: 2) {
                        if model.combineOpen { combineTab.id(UInt64.max) }
                        ForEach(model.tabs) { tab in DocumentTabChip(tab: tab).id(tab.id) }
                    }
                    .padding(.horizontal, Metrics.edgeFadeWidth / 2)
                    .dragContainer(for: TabDragItem.self) { ids in ids.map(TabDragItem.init(id:)) }
                    // A tab let go where nothing took it: over another window it joins that
                    // window, outside every window it gets its own (Docs/MULTI-WINDOW.md).
                    .onDragSessionUpdated { session in
                        guard case .ended(let operation) = session.phase, operation == .cancel || operation == .forbidden,
                              let id = session.draggedItemIDs(for: UInt64.self).first else { return }
                        AppWindows.shared.tabDragEnded(id, from: model, at: NSEvent.mouseLocation)
                    }
                }
                .onChange(of: model.activeTabID) { _, id in
                    if let id { withAnimation(Motion.respecting(reduceMotion, Motion.scroll)) { reader.scrollTo(id, anchor: .center) } }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            Button {
                model.openDialog()
            } label: {
                Label("Open", icon: "plus").labelStyle(.titleAndIcon)
            }
            .buttonStyle(BarButtonStyle())
            // Never squeezed by the tabs: they scroll instead, so "Open" can't wrap and push the
            // + up over the last tab.
            .fixedSize()
            .help("Open a PDF (⌘O)")
        }
        // A tab dropped on the strip's free space moves to the end (from another window, it joins this one).
        .dropDestination(for: TabDragItem.self) { items, _ in
            guard let id = items.first?.id, model.anyTab(id) != nil else { return false }
            model.receiveTab(id, at: nil)
            return true
        }
        .padding(.horizontal, 3)
        .frame(height: Metrics.topBarControlHeight)
        .frameWell()
    }

    private var combineTab: some View {
        TabChip(
            title: String(localized: "Merge PDFs"), symbol: Symbols.name(for: "files"),
            isSelected: model.activeTabID == nil && model.showingCombine, isDirty: false,
            onSelect: { model.activate(nil); model.showingCombine = true },
            onClose: { model.closeCombineTab() })
    }

    // MARK: Centre: modes

    private var modes: some View {
        HStack(spacing: 2) {
            ForEach(WorkspaceMode.tabs) { mode in
                ModeTab(mode: mode, isSelected: mode == (model.mode == .read ? .allTools : model.mode),
                        showsIcon: barWidth >= Metrics.modeIconsMinWidth) {
                    withAnimation(Motion.respecting(reduceMotion, Motion.selection)) { model.switchMode(mode) }
                }
            }
        }
        // Contain, so each tab keeps its own name (All tools, Edit…) under the group label.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mode")
    }

    // MARK: Right: Find, document actions, app controls

    /// Looks like a search field; opens the command search (⌘K).
    private var searchButton: some View {
        Button {
            model.showingCommandSearch = true
        } label: {
            HStack(spacing: 8) {
                Image(icon: "magnifyingglass").foregroundStyle(.secondary)
                Text("Find").font(Typography.body).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Text("⌘K").font(Typography.secondary).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(width: barWidth >= Metrics.modeIconsMinWidth ? Metrics.topBarSearchWidth : Metrics.topBarSearchNarrowWidth, height: Metrics.topBarControlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frameWell()
        .keyboardShortcut("k", modifiers: .command)
        .help("Find tools and commands (⌘K)")
        .accessibilityLabel("Find tools and commands")
    }

    private var documentActions: some View {
        BarGroup(height: Metrics.topBarControlHeight) {
            BarIconButton(symbol: "info.circle", help: "Document properties (⌘D)") { model.run("file.properties") }
                .disabled(!model.hasDocument)
            BarIconButton(symbol: "square.and.arrow.down", help: "Save (⌘S)") { model.run("file.save") }
                .disabled(!model.hasDocument)
            BarIconButton(symbol: "printer", help: "Print (⌘P)") { model.run("print.dialog") }
                .disabled(!model.isEnabled("print.dialog"))
        }
    }

    private var appControls: some View {
        BarGroup(height: Metrics.topBarControlHeight) {
            BarIconButton(symbol: "questionmark.circle", help: "Keyboard shortcuts") { model.run("help.shortcuts") }
            BarIconButton(symbol: model.theme.symbol, help: themeHelp) { model.theme = model.theme.next }
                .contextMenu {
                    Picker("Appearance", selection: Binding(get: { model.theme }, set: { model.theme = $0 })) {
                        ForEach(ThemePreference.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            BarIconButton(symbol: "gearshape", help: "Settings") { model.run("app.preferences") }
        }
    }

    private var themeHelp: LocalizedStringKey {
        switch model.theme {
        case .system: "Display theme: Auto"
        case .light: "Display theme: Light"
        case .dark: "Display theme: Dark"
        }
    }
}

/// One mode in the top bar: white text, dimmed until it is the current mode. The content card rises
/// under the current one (`ModeBump`).
private struct ModeTab: View {
    let mode: WorkspaceMode
    let isSelected: Bool
    let showsIcon: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if showsIcon { Image(icon: mode.symbol).font(.system(size: 14)) }
                // The bold width is reserved invisibly, so selecting a mode never moves the others (A04).
                ZStack {
                    Text(mode.title).font(Typography.bodyEmphasis).hidden()
                    Text(mode.title).font(isSelected ? Typography.bodyEmphasis : Typography.body)
                }
                .lineLimit(1)
                .fixedSize()
            }
            .foregroundStyle(isSelected || isHovered ? .primary : .secondary)
            // Narrow windows give the open documents the room instead.
            .padding(.horizontal, showsIcon ? 14 : 9)
            .frame(height: Metrics.topBarControlHeight)
            // Text sits a little high, clear of the rise under it.
            .offset(y: -2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .animation(Motion.hover, value: isHovered)
        .anchorPreference(key: ModeAnchor.self, value: .bounds) { isSelected ? $0 : nil }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .help(mode.title)
    }
}

extension WorkspaceMode {
    var symbol: String {
        switch self {
        case .allTools, .read: "square.grid.2x2"
        case .edit: "pencil"
        case .convert: "arrow.triangle.2.circlepath"
        case .sign: "signature"
        }
    }
}

/// Where the current mode sits in the top bar.
struct ModeAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// The smooth rise in the content card's top edge that marks the current mode.
struct ModeBump: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        return Path { path in
            path.move(to: point(0, 1))
            path.addCurve(to: point(0.4, 0), control1: point(0.2, 1), control2: point(0.22, 0))
            path.addLine(to: point(0.6, 0))
            path.addCurve(to: point(1, 1), control1: point(0.78, 0), control2: point(0.8, 1))
            path.closeSubpath()
        }
    }
}
