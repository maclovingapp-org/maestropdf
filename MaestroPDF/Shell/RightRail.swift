import SwiftUI

/// The navigation rail at the right edge: panel buttons on top; page, zoom and view controls at the
/// foot.
struct RightRail: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                content.frame(minHeight: proxy.size.height)
            }
            .scrollIndicators(.automatic)
        }
    }

    private var content: some View {
        VStack(spacing: 4) {
            ForEach(RightPanel.rail) { panel in
                if (panel != .accessibility || model.router.rightPanels[.accessibility] != nil) && (panel != .assistant || AssistantStore.offered) {
                    IconButton(panel.symbol, help: LocalizedStringKey(panel.railLabel), size: Metrics.railItem, symbolSize: 14, isSelected: model.rightPanel == panel, resting: Palette.content) {
                        model.toggleRightPanel(panel)
                    }
                    .overlay(alignment: .topTrailing) {
                        if hasContent(panel) {
                            Circle().fill(Palette.marker).frame(width: 7, height: 7).offset(x: -1, y: 1)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            if let tab = model.activeTab { RailFoot(tab: tab) }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    private func hasContent(_ panel: RightPanel) -> Bool {
        guard let tab = model.activeTab else { return false }
        switch panel {
        case .comments: return tab.summary.annotationCount > 0
        case .fields: return tab.summary.formFieldCount > 0
        case .layers: return tab.summary.layerCount > 0
        default: return false
        }
    }
}

struct RailFoot: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @State private var pageText = ""
    @State private var zoomText = ""
    @FocusState private var pageFocused: Bool
    @FocusState private var zoomFocused: Bool

    var body: some View {
        VStack(spacing: 2) {
            TextField("Page", text: $pageText)
                .focused($pageFocused)
                .modifier(RailField(focused: pageFocused))
                .onSubmit { goToTyped() }
                .help("Current page — type a page number or label (such as iv) and press Enter")
                .accessibilityLabel("Current page")
            Text(positionText)
                .font(Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
                .help("Page \(tab.currentPage + 1) of \(tab.pageCount)")
            railButton("chevron.left", "Previous view") { tab.stepHistory(forward: false) }
            railButton("chevron.right", "Next view") { tab.stepHistory(forward: true) }
            railButton("chevron.up", "Previous page") { tab.go(to: tab.currentPage - 1, recordHistory: false) }
                .disabled(tab.currentPage == 0)
            railButton("chevron.down", "Next page") { tab.go(to: tab.currentPage + 1, recordHistory: false) }
                .disabled(tab.currentPage >= tab.pageCount - 1)
            Spacer().frame(height: 6)
            TextField("Zoom", text: $zoomText)
                .focused($zoomFocused)
                .modifier(RailField(focused: zoomFocused))
                .onSubmit { setTypedZoom() }
                .help("Zoom — type a percentage and press Enter")
                .accessibilityLabel("Zoom")
            HStack(spacing: 0) {
                railButton("minus.magnifyingglass", "Zoom out (⌘−)", size: 22) { ViewCommands.zoomStep(tab, in: false) }
                railButton("plus.magnifyingglass", "Zoom in (⌘+)", size: 22) { ViewCommands.zoomStep(tab, in: true) }
            }
            railButton(tab.fit == .width ? "arrow.left.and.right" : "rectangle.portrait.arrowtriangle.2.inward", "Toggle fit page / fit width") {
                tab.fit = tab.fit == .width ? .page : .width
            }
            railButton("rotate.right", "Rotate view clockwise") { tab.viewRotation = (tab.viewRotation + 1) % 4 }
            Menu {
                Button("Fit to Width Scrolling") { model.run("view.fit_width_scrolling") }
                Button("Fit One Full Page") { model.run("view.fit_one_page") }
                Divider()
                Button("Actual Size") { tab.fit = .none; tab.zoom = 1 }
                Button("Fit Visible") { model.run("view.fit_visible") }
                Divider()
                Picker("Page Display", selection: $tab.layout) {
                    ForEach(PageLayout.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Toggle("Show Gaps Between Pages", isOn: $tab.showGaps)
                Toggle("Show Cover Page in Two-Page View", isOn: $tab.coverPage)
                Divider()
                Button("Read Mode") { model.run("view.read_mode") }
                Button("Full Screen Mode") { model.run("view.full_screen") }
            } label: {
                Image(icon: tab.layout.symbol).font(.system(size: 14)).frame(width: Metrics.railItem, height: Metrics.railItem)
            }
            .menuStyle(.button)
            .buttonStyle(IconButtonStyle())
            .menuIndicator(.hidden)
            .help("Page display: \(tab.layout.title)")
            .accessibilityLabel("Page display")
            .accessibilityValue(tab.layout.title)
        }
        .onAppear(perform: sync)
        .onChange(of: model.focusPageField) { _, _ in pageFocused = true }
        .onChange(of: tab.currentPage) { _, _ in if !pageFocused { sync() } }
        .onChange(of: tab.zoom) { _, _ in if !zoomFocused { sync() } }
        .onChange(of: tab.fit) { _, _ in if !zoomFocused { sync() } }
        .onChange(of: tab.displayedZoom) { _, _ in if !zoomFocused { sync() } }
        .onChange(of: pageFocused) { _, focused in if !focused { sync() } }
        .onChange(of: zoomFocused) { _, focused in if !focused { sync() } }
    }

    private func railButton(_ symbol: String, _ help: LocalizedStringKey, size: CGFloat = 30, action: @escaping () -> Void) -> some View {
        IconButton(symbol, help: help, size: size, symbolSize: 13, action: action)
    }

    private var positionText: String {
        let label = tab.pageLabel(tab.currentPage)
        return label == "\(tab.currentPage + 1)" ? "\(tab.pageCount)" : "\(tab.currentPage + 1)/\(tab.pageCount)"
    }

    private func sync() {
        pageText = tab.pageLabel(tab.currentPage)
        zoomText = tab.displayedZoom.formatted(.percent.precision(.fractionLength(0)))
    }

    private func goToTyped() {
        let typed = pageText.trimmingCharacters(in: .whitespaces)
        if let index = tab.summary.pages.firstIndex(where: { $0.label == typed }) {
            tab.go(to: index)
        } else if let number = Int(typed) {
            tab.go(to: number - 1)
        }
        pageFocused = false
        sync()
    }

    private func setTypedZoom() {
        // Parse in the person's locale, with or without the % sign (F03).
        let typed = zoomText.trimmingCharacters(in: .whitespaces)
        let parsed = (try? Double(typed, format: .percent)) ?? (try? Double(typed, format: .number)).map { $0 / 100 }
        if let value = parsed, value > 0 {
            tab.fit = .none
            tab.zoom = min(max(value, 0.08), 64)
        }
        zoomFocused = false
        sync()
    }
}

/// The rail's page and zoom fields: centred, with no side padding, so "6400%" fits.
private struct RailField: ViewModifier {
    let focused: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        content
            .textFieldStyle(.plain)
            .multilineTextAlignment(.center)
            .font(Typography.secondaryMedium)
            .frame(width: Metrics.railFieldWidth, height: 24)
            .background(Palette.content, in: shape)
            .overlay { shape.strokeBorder(Palette.accent, lineWidth: 1.5).opacity(focused ? 1 : 0).allowsHitTesting(false) }
    }
}

/// The inspector column: the rounded panel with the registered content for `panel`.
struct InspectorHost: View {
    @Environment(AppModel.self) private var model
    let panel: RightPanel

    var body: some View {
        InspectorPanel {
            if let make = model.router.rightPanels[panel] {
                make()
            } else {
                VStack(spacing: 0) {
                    InspectorHeader(title: panel.title)
                    EmptyStateView(symbol: panel.symbol, message: String(localized: "Nothing to show yet."))
                    Spacer()
                }
            }
        }
    }
}

/// The standard header row inside the inspector panel, with a close button.
struct InspectorHeader<Trailing: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    var count: String?
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        PanelHeader(title: title, count: count, subtitle: subtitle) {
            trailing
            IconButton("xmark", help: "Close", size: 24, symbolSize: 12) { model.rightPanel = nil }
        }
        .padding(.horizontal, Metrics.panelPadding)
        .padding(.top, 4)
    }
}

extension InspectorHeader where Trailing == EmptyView {
    init(title: String, count: String? = nil, subtitle: String? = nil) {
        self.init(title: title, count: count, subtitle: subtitle) { EmptyView() }
    }
}
