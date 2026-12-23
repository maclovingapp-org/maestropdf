import AppKit
import SwiftUI

@MainActor
enum CompareActions {
    /// Compare the chosen older document with the active one and show the differences.
    static func run(_ model: AppModel) {
        let store = ReviewToolsStore.shared
        guard let tab = model.activeTab, let old = store.compareOld else { return }
        let pages: [UInt32]
        do {
            pages = try reviewParsePageSelection(text: store.comparePages, count: UInt32(tab.pageCount))
        } catch {
            model.errorMessage = error.reviewMessage
            return
        }
        do {
            let result = try model.engine.compareDocuments(old: old, new: tab.id, pages: pages)
            let n = result.changes.count
            // Side by side when the old version is open in a tab and the window has the room.
            let wide = (NSApp.keyWindow?.contentLayoutRect.width ?? 1440) >= 1000
            store.comparison = CompareState(old: old, new: tab.id, result: result, selected: nil, sideBySide: model.tab(old) != nil && wide)
            model.rightPanel = .compare
            model.lastRightPanel = .compare
            model.toast(n == 0 ? String(localized: "The text is the same") : (n == 1 ? String(localized: "1 difference found") : String(localized: "\(n) differences found")))
        } catch {
            model.errorMessage = error.reviewMessage
        }
    }

    /// Go › Next/Previous Difference: the change after (or before) the selected one, wrapping.
    static func step(_ model: AppModel, forward: Bool) {
        guard let s = ReviewToolsStore.shared.comparison, !s.result.changes.isEmpty else { return }
        let count = min(s.result.changes.count, 2000)
        let next = s.selected.map { (forward ? $0 + 1 : $0 - 1 + count) % count } ?? (forward ? 0 : count - 1)
        select(model, next)
    }

    static var hasDifferences: Bool { !(ReviewToolsStore.shared.comparison?.result.changes.isEmpty ?? true) }

    static func select(_ model: AppModel, _ i: Int) {
        let store = ReviewToolsStore.shared
        guard var s = store.comparison, s.result.changes.indices.contains(i) else { return }
        s.selected = i
        store.comparison = s
        let ch = s.result.changes[i]
        if let tab = model.tab(s.new) {
            tab.go(to: Int(ch.new.page))
            if let r = ch.new.rects.first ?? ch.new.near { ReviewFlash.shared.show(document: tab.id, page: Int(ch.new.page), rect: r) }
        }
        // The old file's half jumps to its side of the change too.
        if let old = model.tab(s.old) {
            old.go(to: Int(ch.old.page))
        }
    }

    static func mark(_ model: AppModel) {
        guard let s = ReviewToolsStore.shared.comparison, let tab = model.tab(s.new) else { return }
        do {
            let marked = try model.engine.markDifferences(old: s.old, new: s.new, pages: s.result.pages)
            tab.update(marked.summary)
            model.refreshCommands()
            model.toast(marked.added == 1 ? String(localized: "Added 1 comment") : String(localized: "Added \(marked.added) comments"))
        } catch {
            model.errorMessage = error.reviewMessage
        }
    }

    static func report(_ model: AppModel) {
        guard let s = ReviewToolsStore.shared.comparison else { return }
        do {
            let bytes = try model.engine.compareReport(old: s.old, new: s.new, pages: s.result.pages)
            model.openNew(name: "Compare Report.pdf", bytes: bytes)
        } catch {
            model.errorMessage = error.reviewMessage
        }
    }

    static func clear(_ model: AppModel) {
        ReviewToolsStore.shared.comparison = nil
        model.rightPanel = nil
    }
}

/// Compare Files: pick the older document (upstream `compare_ui::body`).
struct CompareFilesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = ReviewToolsStore.shared
        let new = model.activeTab
        let others = model.tabs.filter { $0.id != new?.id }
        let count = new?.pageCount ?? 0
        let pagesError: String? = {
            do { _ = try reviewParsePageSelection(text: store.comparePages, count: UInt32(count)); return nil } catch { return error.reviewMessage }
        }()
        DialogScaffold(symbol: Symbols.name(for: "git-compare"), title: String(localized: "Compare files"),
                       subtitle: String(localized: "Shows what changed between an older and a newer version of a document."), width: 480) {
            VStack(alignment: .leading, spacing: 10) {
                Form {
                    Picker("Old file:", selection: $store.compareOld) {
                        if others.isEmpty { Text("Open the older version first").tag(UInt64?.none) }
                        ForEach(others) { Text($0.title).tag(UInt64?.some($0.id)) }
                    }
                    LabeledContent("New file:") { Text(new?.title ?? "").fontWeight(.semibold).lineLimit(1).truncationMode(.middle) }
                    TextField("Pages:", text: $store.comparePages, prompt: Text("1-\(count)"))
                        .accessibilityLabel("Pages")
                }
                if let pagesError { Text(pagesError).font(Typography.secondary).foregroundStyle(Palette.danger) }
                Text("Text is compared word by word; the differences are shown on the new file.").font(Typography.secondary).foregroundStyle(.secondary)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Compare"), primaryEnabled: store.compareOld != nil && pagesError == nil,
                          cancel: { dismiss() }, primary: {
                dismiss()
                CompareActions.run(model)
            })
        }
        .onAppear {
            if store.compareOld.map({ o in !others.contains { $0.id == o } }) ?? true { store.compareOld = others.first?.id }
        }
    }
}

/// The Compare panel: counts, filters, view mode, actions and the list of changes.
struct ComparePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        let s = store.comparison.flatMap { $0.new == model.activeTabID ? $0 : nil }
        VStack(spacing: 0) {
            InspectorHeader(title: RightPanel.compare.title, count: s.map { "\($0.result.changes.count)" })
            if let s {
                CompareContent(state: s)
            } else {
                Text("Compare this file with an older version: Compare files… in All tools.")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Metrics.panelPadding)
                Spacer(minLength: 0)
            }
        }
    }
}

private struct CompareContent: View {
    @Environment(AppModel.self) private var model
    let state: CompareState

    var body: some View {
        let c = state.result
        VStack(alignment: .leading, spacing: 8) {
            if c.identical { Text("No differences in the text.").font(Typography.body) }
            FlowCounts(items: [
                (CompareShading.colour(.replaced), "\(c.replaced) \(String(localized: "Replaced"))"),
                (CompareShading.colour(.inserted), "\(c.inserted) \(String(localized: "Inserted"))"),
                (CompareShading.colour(.deleted), "\(c.deleted) \(String(localized: "Deleted"))"),
                (CompareShading.visual, "\(c.visual.count) \(String(localized: "Visual"))"),
            ])
            HStack(spacing: 10) {
                Text("Show:")
                Toggle("Text", isOn: binding(\.showText))
                Toggle("Visual", isOn: binding(\.showVisual))
            }
            .toggleStyle(.checkbox)
            Picker("View", selection: viewMode) {
                Text("Side by side").tag(CompareViewMode.sideBySide)
                Text("Overlay").tag(CompareViewMode.overlay)
                Text("New file only").tag(CompareViewMode.newOnly)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if state.overlay {
                // Fade between the two versions: where they differ, the change shows as the slider moves.
                HStack(spacing: 8) {
                    Text("New").font(Typography.secondary).foregroundStyle(.secondary)
                    Slider(value: Binding(get: { ReviewToolsStore.shared.comparison?.overlayMix ?? 0.5 },
                                          set: { ReviewToolsStore.shared.comparison?.overlayMix = $0 }), in: 0...1)
                        .accessibilityLabel(Text("Overlay mix between the new and old file"))
                    Text("Old").font(Typography.secondary).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Button("Mark as comments") { CompareActions.mark(model) }
                Button("Report…") { CompareActions.report(model) }
                Button("Clear") { CompareActions.clear(model) }
            }
            .controlSize(.small)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if state.showText {
                        ForEach(Array(c.changes.prefix(2000).enumerated()), id: \.offset) { i, ch in
                            ChangeRow(change: ch, isSelected: state.selected == i) { CompareActions.select(model, i) }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, Metrics.panelPadding)
        .padding(.top, 4)
    }

    private var viewMode: Binding<CompareViewMode> {
        Binding(get: {
            guard let s = ReviewToolsStore.shared.comparison else { return .newOnly }
            return s.overlay ? .overlay : (s.sideBySide ? .sideBySide : .newOnly)
        }, set: { mode in
            ReviewToolsStore.shared.comparison?.overlay = mode == .overlay
            ReviewToolsStore.shared.comparison?.sideBySide = mode == .sideBySide
        })
    }

    private func binding(_ key: WritableKeyPath<CompareState, Bool>) -> Binding<Bool> {
        Binding(get: { ReviewToolsStore.shared.comparison?[keyPath: key] ?? false }, set: { ReviewToolsStore.shared.comparison?[keyPath: key] = $0 })
    }
}

private struct FlowCounts: View {
    let items: [(Color, String)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(item.0).frame(width: 10, height: 10)
                    Text(item.1).font(Typography.body).lineLimit(1)
                }
            }
        }
    }
}

private struct ChangeRow: View {
    let change: CompareChange
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2, style: .continuous).fill(CompareShading.colour(change.kind)).frame(width: 4).frame(minHeight: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(kindLabel) · \(String(localized: "page")) \(change.new.page + 1)").font(Typography.secondary).foregroundStyle(.secondary)
                    Text(text).font(Typography.body).lineLimit(3).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).fill(isSelected ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackingHover($isHovered)
        .help(text)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var kindLabel: String {
        switch change.kind {
        case .replaced: String(localized: "Replaced")
        case .inserted: String(localized: "Inserted")
        case .deleted: String(localized: "Deleted")
        }
    }

    private var text: String {
        switch change.kind {
        case .replaced: "\"\(change.old.text)\" → \"\(change.new.text)\""
        case .inserted: "+ \"\(change.new.text)\""
        case .deleted: "− \"\(change.old.text)\""
        }
    }
}

enum CompareViewMode: Hashable { case sideBySide, overlay, newOnly }

/// The compare view in place of the canvas: side by side (old left, new right, each with its
/// caption and shading, zoomed and scrolled together), or the new file alone.
struct CompareWorkspace: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = ReviewToolsStore.shared
        if let tab = model.activeTab {
            if let s = store.comparison, s.overlay, s.new == tab.id, let old = model.tab(s.old), old.id != tab.id {
                // The old file over the new, scrolled and zoomed together; the new one takes the clicks.
                ZStack {
                    DocumentCanvas(tab: tab, scrollSync: .compare)
                    DocumentCanvas(tab: old, scrollSync: .compare)
                        .opacity(s.overlayMix)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .onChange(of: tab.zoom, initial: true) { _, _ in follow(old, tab) }
                .onChange(of: tab.fit) { _, _ in follow(old, tab) }
                .onChange(of: tab.layout) { _, _ in follow(old, tab) }
                .onChange(of: tab.showGaps) { _, _ in follow(old, tab) }
                .onChange(of: tab.viewRotation) { _, _ in follow(old, tab) }
            } else if let s = store.comparison, s.sideBySide, s.new == tab.id, let old = model.tab(s.old), old.id != tab.id {
                HStack(spacing: 0) {
                    half(old, caption: String(localized: "Old file: \(old.title)"), leading: Metrics.hotbarClearance)
                    Divider()
                    half(tab, caption: String(localized: "New file: \(tab.title)"), leading: 0)
                }
                .onChange(of: tab.zoom, initial: true) { _, _ in follow(old, tab) }
                .onChange(of: tab.fit) { _, _ in follow(old, tab) }
                .onChange(of: tab.layout) { _, _ in follow(old, tab) }
                .onChange(of: tab.showGaps) { _, _ in follow(old, tab) }
                .onChange(of: tab.viewRotation) { _, _ in follow(old, tab) }

            } else {
                DocumentCanvas(tab: tab)
            }
        }
    }

    private func half(_ tab: DocumentTab, caption: String, leading: CGFloat) -> some View {
        VStack(spacing: 0) {
            Text(caption)
                .font(Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .padding(.leading, leading)
                .background(Palette.window)
                .help(caption)
            Divider()
            // Both halves scroll together, offset for offset.
            DocumentCanvas(tab: tab, scrollSync: .compare)
        }
    }

    /// The old half follows the new half's zoom, fit and layout.
    private func follow(_ old: DocumentTab, _ new: DocumentTab) {
        if old.zoom != new.zoom { old.zoom = new.zoom }
        if old.fit != new.fit { old.fit = new.fit }
        if old.layout != new.layout { old.layout = new.layout }
        if old.showGaps != new.showGaps { old.showGaps = new.showGaps }
        if old.viewRotation != new.viewRotation { old.viewRotation = new.viewRotation }
    }
}
