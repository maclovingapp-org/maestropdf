import AppKit
import SwiftUI

/// The document canvas with this area's floating pieces over it: the find bar (top right) and
/// the page size hint (bottom left, while the pointer is in that quadrant).
struct ReadingCanvas: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @State private var showsSizeHint = false
    @Environment(\.panelInsets) private var insets

    var body: some View {
        let state = ReadingStore.state(for: tab)
        DocumentCanvas(tab: tab)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { state.viewport = $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                let leading = insets.leading + (model.mode == .read ? 0 : Metrics.hotbarClearance)
                state.readingCorner = CGPoint(x: frame.minX + leading, y: frame.minY)
                state.readingArea = CGSize(width: max(frame.width - leading - insets.trailing, 1), height: frame.height)
            }
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case let .active(p):
                    let size = state.viewport
                    // The quadrant of the visible document area, between the floating panels.
                    let visibleWidth = size.width - insets.leading - insets.trailing
                    showsSizeHint = p.x > insets.leading && p.x < insets.leading + visibleWidth / 2 && p.y > size.height / 2
                case .ended:
                    showsSizeHint = false
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showsSizeHint, tab.summary.pages.indices.contains(tab.currentPage) {
                    let p = tab.summary.pages[tab.currentPage]
                    Text(PageSizeFormat.text(width: p.width, height: p.height))
                        .font(Typography.body)
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .floating(in: Capsule())
                        .padding(14)
                        .padding(.leading, insets.leading)
                        .allowsHitTesting(false)
                        .accessibilityLabel(Text("Page size \(PageSizeFormat.text(width: p.width, height: p.height))"))
                }
            }
            .overlay(alignment: .topTrailing) {
                if let find = state.find, !find.inPanel {
                    // Kept between the floating panels; the field gives way when that gap is narrow.
                    FindBar(tab: tab, find: find)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.top, 12)
                        .padding(.leading, 12 + insets.leading + (model.mode == .read ? 0 : Metrics.hotbarClearance))
                        .padding(.trailing, 18 + insets.trailing)
                }
            }
            .onChange(of: tab.revision) { _, revision in state.sync(revision: revision) }
            .onChange(of: model.tabs.map(\.id)) { _, ids in ReadingStore.prune(open: ids) }
    }
}

/// The floating find bar (⌘F): query, status, previous/next, options and close.
struct FindBar: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    @Bindable var find: FindState
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(icon: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find text", text: $find.query)
                .textFieldStyle(.plain)
                .frame(minWidth: 90, idealWidth: 220, maxWidth: 220)
                .focused($focused)
                .onSubmit {
                    ReadingActions.step(model, forward: !NSEvent.modifierFlags.contains(.shift))
                    focused = true
                }
                .onKeyPress(.escape) {
                    ReadingActions.closeFind(tab)
                    return .handled
                }
                .accessibilityLabel("Find text")
            Text(status)
                .font(Typography.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
            IconButton("chevron.up", help: "Previous (⇧⌘G)", size: Metrics.headerButton, symbolSize: 12) { ReadingActions.step(model, forward: false) }
            IconButton("chevron.down", help: "Next (⌘G)", size: Metrics.headerButton, symbolSize: 12) { ReadingActions.step(model, forward: true) }
            Menu {
                Toggle("Whole words only", isOn: $find.wholeWords)
                Toggle("Case-sensitive", isOn: $find.caseSensitive)
            } label: {
                Image(icon: Symbols.name(for: "settings-2")).font(.system(size: 12)).frame(width: 26, height: 26)
            }
            .menuStyle(.button)
            .buttonStyle(IconButtonStyle(isSelected: find.wholeWords || find.caseSensitive))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Find options")
            .accessibilityLabel("Find options")
            IconButton("xmark", help: "Close (Esc)", size: Metrics.headerButton, symbolSize: 12) { ReadingActions.closeFind(tab) }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: Metrics.barControlHeight)
        .floating(in: Capsule())
        // Focus once the field is in the window; an immediate request can lose to the canvas.
        .task {
            try? await Task.sleep(for: .milliseconds(60))
            focused = true
        }
        .onChange(of: find.focusRequest) { _, _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                focused = true
            }
        }
        .onChange(of: find.key, initial: true) { _, _ in ReadingActions.rerun(find, model: model, tab: tab) }
    }

    private var status: String {
        guard !find.query.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        let pages = tab.pageCount
        if find.matches.isEmpty {
            return find.searchedPages < pages ? String(localized: "Searching… \(find.searchedPages)/\(pages)") : String(localized: "No matches")
        }
        let more = find.searchedPages < pages ? "+" : ""
        return String(localized: "\((find.current ?? -1) + 1) of \(find.matches.count)\(more)")
    }
}
