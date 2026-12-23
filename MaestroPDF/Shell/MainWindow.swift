import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The main window: the upstream app's structure (tab strip, mode bar, tools pane, canvas, inspector, rail)
/// in the owner's 2026-12-19 look: a black frame, one off-white card, grey panels (Docs/DESIGN.md).
struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            // One row on the black frame: tabs, modes, Find and actions (owner decision 2026-11-11).
            TopBar()
            // One opaque rounded card on the black frame. Clipped to the card: on macOS 26 a scroll view also draws into the
            // title bar area above it.
            workspace
                .background(Palette.window, in: containerShape)
                .clipShape(containerShape)
                .padding([.horizontal, .bottom], Metrics.containerMargin)
        }
        .backgroundPreferenceValue(ModeAnchor.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    // Light behind the current mode; it travels with the rise.
                    Halo(color: Pastel.periwinkle.core, diameter: 90, strength: 0.14, reach: 2.6)
                        .position(x: proxy[anchor].midX, y: Metrics.topBarHeight)
                        .animation(Motion.respecting(reduceMotion, Motion.selection), value: model.mode)
                    ModeBump()
                        .fill(Palette.window)
                        .frame(width: Metrics.modeBump.width, height: Metrics.modeBump.height + 1)
                        .position(x: proxy[anchor].midX, y: Metrics.topBarHeight - Metrics.modeBump.height / 2 + 0.5)
                        .animation(Motion.respecting(reduceMotion, Motion.selection), value: model.mode)
                }
            }
            .accessibilityHidden(true)
        }
        .background { FrameBackdrop() }
        .appStyle()
        .ignoresSafeArea()
        .overlay(alignment: .bottom) { ToastStack() }
        .overlay(alignment: .top) {
            if model.showingCommandSearch {
                // Grows slightly from the top as it opens (Docs/MOTION-AUDIT.md F6).
                CommandSearch()
                    .padding(.top, Metrics.topBarHeight + 6)
                    .transition(.asymmetric(
                        insertion: Motion.reduces(reduceMotion) ? .identity : .scale(scale: 0.97, anchor: .top),
                        removal: .identity))
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Metrics.inspectorRadius, style: .continuous)
                    .strokeBorder(Pastel.lilac.fill, lineWidth: 4)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .alert(String(localized: "Something went wrong"), isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .sheet(item: $model.passwordPrompt) { prompt in PasswordSheet(prompt: prompt) }
        .sheet(isPresented: Binding(get: { model.activeDialog.flatMap { model.router.dialogs[$0] } != nil }, set: { if !$0 { model.activeDialog = nil } })) {
            if let key = model.activeDialog, let make = model.router.dialogs[key] { make() }
        }
        .modifier(UnsavedCloseAlert())
        .confirmationDialog(String(localized: "Merge \(model.mergeOffer.count) PDFs into one?"),
                            isPresented: Binding(get: { !model.mergeOffer.isEmpty }, set: { if !$0 { model.mergeOffer = [] } })) {
            Button("Merge into One PDF") { model.mergeFiles(model.mergeOffer); model.mergeOffer = [] }
                .keyboardShortcut(.defaultAction)
            Button("Open Each") { model.mergeOffer.forEach { model.open(url: $0) }; model.mergeOffer = [] }
            Button("Cancel", role: .cancel) { model.mergeOffer = [] }
        } message: {
            Text("You can reorder the files and choose page ranges before merging.")
        }
        .confirmationDialog(tabDropTitle, isPresented: Binding(get: { model.tabDropOffer != nil }, set: { if !$0 { model.tabDropOffer = nil } })) {
            Button("Merge into One PDF") { if let offer = model.tabDropOffer { model.mergeTabs(offer) }; model.tabDropOffer = nil }
                .keyboardShortcut(.defaultAction)
            Button("Move Tab Here") { if let offer = model.tabDropOffer { model.moveTab(offer) }; model.tabDropOffer = nil }
            Button("Cancel", role: .cancel) { model.tabDropOffer = nil }
        } message: {
            Text("Merging opens both on the Merge PDFs page, where you can reorder them first.")
        }
        .translatePanel()
        .onAppear { SettingsOpener.action = { openSettings() } }
        // The window's close button shows the edited mark while any document has unsaved changes.
        // Remember the open files and their pages for the next launch.
        .onChange(of: model.tabs.map { "\($0.url?.path ?? "")#\($0.currentPage)#\($0.zoom)#\($0.fit)#\($0.layout)" }
                  + [model.rightPanel?.rawValue ?? "", "\(model.activeTabID ?? 0)"]) { _, _ in model.rememberSessionSoon() }
        .onChange(of: model.tabs.map(\.isDirty), initial: true) { _, dirty in
            model.window?.isDocumentEdited = dirty.contains(true)
        }
        .animation(Motion.presenting(reduceMotion), value: model.rightPanel)
        .animation(Motion.presenting(reduceMotion), value: model.leftOpen)
        // ⌘K opens on the panel spring and closes at once, like Spotlight.
        .animation(model.showingCommandSearch ? Motion.presenting(reduceMotion) : nil, value: model.showingCommandSearch)
    }

    @State private var dropTargeted = false

    private var tabDropTitle: String {
        guard let offer = model.tabDropOffer, let a = model.tab(offer.target), let b = model.anyTab(offer.dragged) else { return "" }
        return String(localized: "Merge “\(a.title)” and “\(b.title)”?")
    }

    /// Opens dropped PDFs, images and text files; anything else is refused. Two or more PDFs ask
    /// whether to merge them into one PDF or open each in its own tab.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let app = model
        let found = DroppedURLs(count: providers.count)
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                found.set(index, url)
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                let urls = found.urls.filter { url in
                    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
                    return type.conforms(to: .pdf) || type.conforms(to: .image) || type.conforms(to: .plainText)
                }
                app.openOrOfferMerge(urls)
            }
        }
        return !providers.isEmpty
    }

    private var showsToolsPane: Bool { model.leftOpen && model.mode != .read && !model.allToolsExpanded }
    private var showsInspector: Bool { model.hasDocument && model.rightPanel != nil && !model.allToolsExpanded }

    @State private var workspaceWidth: CGFloat = 1440

    /// Widths actually used: the saved widths, reduced toward each pane's minimum when the window is
    /// too narrow to keep `Metrics.canvasMinWidth` for the document (R01: panes compress first).
    private var fittedWidths: (tools: CGFloat, inspector: CGFloat) {
        let rail = model.hasDocument ? Metrics.railWidth : 0
        var tools = showsToolsPane ? model.toolsPaneWidth : 0
        var inspector = showsInspector ? model.inspectorWidth : 0
        let gutters = showsInspector ? 2 * Metrics.gutter : 0
        var excess = tools + inspector + gutters + rail + Metrics.canvasMinWidth - workspaceWidth
        if excess > 0, showsInspector {
            let cut = min(excess, inspector - Metrics.inspectorRange.lowerBound)
            inspector -= cut; excess -= cut
        }
        if excess > 0, showsToolsPane {
            let cut = min(excess, tools - Metrics.toolsPaneRange.lowerBound)
            tools -= cut
        }
        return (tools, inspector)
    }

    /// The space each side's panels cover, including their outer and inner gutters.
    /// The centre content is laid out between them; the canvas still scrolls underneath.
    private var panelInsets: EdgeInsets {
        let g = Metrics.gutter
        let widths = fittedWidths
        let tools = showsToolsPane ? widths.tools + 2 * g : 0
        let right = model.hasDocument ? (showsInspector ? widths.inspector : 0) + Metrics.railWidth + 2 * g : 0
        let prefs = Preferences.shared
        let toolsLeading = prefs.toolsSide == .left
        let railLeading = prefs.railSide == .left
        return EdgeInsets(top: 0, leading: (toolsLeading ? tools : 0) + (railLeading ? right : 0), bottom: 0,
                          trailing: (toolsLeading ? 0 : tools) + (railLeading ? 0 : right))
    }

    private var workspace: some View {
        let prefs = Preferences.shared
        return ZStack(alignment: .top) {
            CenterArea()
                .environment(\.panelInsets, panelInsets)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Flat rounded panels over the content; the gap between them passes clicks through.
            HStack(alignment: .top, spacing: 0) {
                if prefs.railSide == .left { inspectorGroup(onRight: false) }
                if prefs.toolsSide == .left { toolsPanel(handleEdge: .trailing) }
                Spacer(minLength: 0)
                if prefs.toolsSide == .right { toolsPanel(handleEdge: .leading) }
                if prefs.railSide == .right { inspectorGroup(onRight: true) }
            }
            .padding(Metrics.gutter)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
    }

    private var containerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.containerRadius, style: .continuous)
    }

    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.inspectorRadius, style: .continuous)
    }

    @ViewBuilder
    private func toolsPanel(handleEdge: HorizontalEdge) -> some View {
        @Bindable var model = model
        if showsToolsPane {
            // As tall as its content (it scrolls when the window is shorter), pinned to the top.
            ToolsPane()
                .frame(width: fittedWidths.tools)
                .background(Palette.panelFill, in: panelShape)
                .clipShape(panelShape)
                .overlay { LitEdge(shape: panelShape) }
                .overlay(alignment: handleEdge == .trailing ? .trailing : .leading) {
                    PaneResizeHandle(width: $model.toolsPaneWidth, range: Metrics.toolsPaneRange, edge: handleEdge)
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(handleEdge == .trailing ? .trailing : .leading, Metrics.gutter)
                .transition(Motion.glassSlide(from: handleEdge == .trailing ? .leading : .trailing, reduceMotion: reduceMotion))
        }
    }

    /// The inspector and the rail share one flat rounded panel; with the inspector closed the rail is
    /// a slim strip on its own.
    @ViewBuilder
    private func inspectorGroup(onRight: Bool) -> some View {
        @Bindable var model = model
        if model.hasDocument {
            HStack(spacing: 0) {
                if !onRight { RightRail().frame(width: Metrics.railWidth) }
                if showsInspector, let panel = model.rightPanel {
                    if !onRight { Divider().padding(.vertical, 12) }
                    InspectorHost(panel: panel)
                        .frame(width: fittedWidths.inspector)
                        .transition(Motion.slide(from: onRight ? .trailing : .leading, reduceMotion: reduceMotion))
                    if onRight { Divider().padding(.vertical, 12) }
                }
                if onRight { RightRail().frame(width: Metrics.railWidth) }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Palette.panelFill, in: panelShape)
            .clipShape(panelShape)
            .overlay { LitEdge(shape: panelShape) }
            .overlay(alignment: onRight ? .leading : .trailing) {
                if showsInspector {
                    PaneResizeHandle(width: $model.inspectorWidth, range: Metrics.inspectorRange, edge: onRight ? .leading : .trailing)
                }
            }
            .padding(onRight ? .leading : .trailing, Metrics.gutter)
        }
    }
}

/// How much of the centre is covered by floating panels on each side.
extension EnvironmentValues {
    @Entry var panelInsets = EdgeInsets()
}

/// A thin, keyboard-inert drag handle on a pane edge that resizes it within `range`.
struct PaneResizeHandle: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let edge: HorizontalEdge
    @State private var start: CGFloat?

    var body: some View {
        Rectangle()
            .fill(.clear)
            .frame(width: 6)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if start == nil { start = width }
                        let delta = edge == .trailing ? value.translation.width : -value.translation.width
                        width = min(max((start ?? width) + delta, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in start = nil }
            )
            .accessibilityHidden(true)
    }
}

/// The centre: the expanded All tools view, Home, a workspace (Combine), or the document.
struct CenterArea: View {
    @Environment(AppModel.self) private var model
    @Environment(\.panelInsets) private var insets

    var body: some View {
        if let tab = model.activeTab, !model.allToolsExpanded {
            DocumentArea(tab: tab)
        } else {
            Group {
                if model.allToolsExpanded {
                    AllToolsFullView()
                } else if model.showingCombine, let combine = model.router.workspaces["combine"] {
                    combine()
                } else if let home = model.router.workspaces["home"] {
                    home()
                } else {
                    HomeView()
                }
            }
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
        }
    }
}

/// A document: its notice bar, the canvas, and the floating hotbar.
struct DocumentArea: View {
    @Environment(AppModel.self) private var model
    @Environment(\.panelInsets) private var insets
    let tab: DocumentTab

    var body: some View {
        ZStack(alignment: .topLeading) {
            Palette.pasteboard
            VStack(spacing: 0) {
                NoticeArea(tab: tab)
                    // With no panel on a side, one gutter keeps the bar off the card's edge.
                    .padding(.leading, max(insets.leading, Metrics.gutter))
                    .padding(.trailing, max(insets.trailing, Metrics.gutter))
                    .padding(.top, NoticeArea.isShowing(model: model, tab: tab) ? Metrics.gutter : 0)
                ZStack(alignment: .topLeading) {
                    if workspaceKey == "canvas" {
                        // Full width: pages scroll under the side panels, laid out between them.
                        (model.router.workspaces["canvas"]?() ?? AnyView(DocumentCanvas(tab: tab)))
                    } else if let custom = model.router.workspaces[workspaceKey] {
                        // Laid out between the panels already, so its canvases inset nothing more.
                        custom()
                            .environment(\.panelInsets, EdgeInsets())
                            .padding(.leading, insets.leading)
                            .padding(.trailing, insets.trailing)
                    }
                    if model.mode != .read, workspaceKey == "canvas" {
                        Hotbar()
                            .padding(Metrics.hotbarEdge)
                            .padding(.leading, insets.leading)
                    }
                    ForEach(model.router.documentOverlays, id: \.key) { overlay in
                        overlay.make(tab)
                            .padding(.leading, insets.leading)
                            .padding(.trailing, insets.trailing)
                    }
                }
            }
        }
    }

    /// Organize, Compare or an area's override (OCR correction…) replace the canvas while open.
    private var workspaceKey: String {
        if let key = model.workspaceOverride, model.router.workspaces[key] != nil { return key }
        return model.leftPanel == .organize ? "organize" : (model.rightPanel == .compare ? "compare" : "canvas")
    }
}

/// Notice bars that feature areas provide. Only one shows at a time: the lowest `priority`
/// whose provider returns a view (upstream `notices` order: disk changed 10, snapshot 20,
/// signatures 30, scripts off 40, secured 50, XFA 60, form fields 65, repaired 70, warnings 80).
@MainActor
enum NoticeRegistry {
    typealias Provider = @MainActor (AppModel, DocumentTab) -> AnyView?
    static var providers: [(priority: Int, key: String, make: Provider)] = []

    static func add(_ key: String, priority: Int, _ make: @escaping Provider) {
        providers.removeAll { $0.key == key }
        providers.append((priority, key, make))
        providers.sort { $0.priority < $1.priority }
    }
}

/// The notice bar for the document (one at a time).
struct NoticeArea: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab

    var body: some View {
        if let notice = NoticeRegistry.providers.lazy.compactMap({ $0.make(model, tab) }).first {
            notice
        } else if !tab.noticeDismissed, tab.summary.formFieldCount > 0 {
            NoticeBar(
                symbol: Symbols.name(for: "text-cursor-input"),
                message: String(localized: "This document contains \(tab.summary.formFieldCount) interactive form fields."),
                onDismiss: { tab.noticeDismissed = true }
            ) {
                if (try? model.engine.formPermissions(document: tab.id).canFill) ?? false {
                    PillButton(title: String(localized: "Fill from My Card")) { FillFromCard.run(model, tab) }
                        .help(String(localized: "Fill empty fields with your name, email, phone and address from Contacts"))
                }
                PillButton(title: tab.fieldHighlights ? String(localized: "Hide field highlights") : String(localized: "Highlight fields"), isPrimary: tab.fieldHighlights) {
                    tab.fieldHighlights.toggle()
                }
            }
        }
    }

    static func isShowing(model: AppModel, tab: DocumentTab) -> Bool {
        NoticeRegistry.providers.contains { $0.make(model, tab) != nil } || (!tab.noticeDismissed && tab.summary.formFieldCount > 0)
    }
}

/// Toasts at the bottom centre.
struct ToastStack: View {
    /// Extra room an area reserves at the bottom (a progress card), so toasts sit above it.
    @MainActor static var extraBottomProvider: (@MainActor () -> CGFloat)?
    @MainActor static var extraBottom: CGFloat { extraBottomProvider?() ?? 0 }

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.toasts) { toast in
                ToastView(toast: toast)
                    .transition(Motion.slide(from: .bottom, reduceMotion: reduceMotion))
            }
        }
        .padding(.bottom, 28 + ToastStack.extraBottom)
        .frame(maxWidth: 560)
        .animation(Motion.presenting(reduceMotion), value: model.toasts)
    }
}

/// One toast: an icon for its kind, its title when it has one, then the message. A one-line
/// toast is a capsule; a titled one a rounded rectangle.
struct ToastView: View {
    @Environment(AppModel.self) private var model
    let toast: Toast
    @State private var hovered = false
    @FocusState private var focusedAction: UUID?

    var body: some View {
        HStack(alignment: toast.title == nil ? .center : .firstTextBaseline, spacing: 10) {
            if let symbol = toast.kind.symbol {
                Image(icon: symbol)
                    .font(Typography.body)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let title = toast.title {
                    Text(title).font(Typography.bodyEmphasis)
                }
                Text(toast.message).font(Typography.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !toast.actions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(toast.actions) { action in
                        Button(action.title) {
                            model.holdToast(toast.id, false)
                            action.perform()
                            model.toasts.removeAll { $0.id == toast.id }
                        }
                        .buttonStyle(.pill)
                        .controlSize(.small)
                        .focused($focusedAction, equals: action.id)
                    }
                }
                .padding(.leading, 6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, toast.title == nil ? 10 : 12)
        .pastel(pastel, in: shape)
        .shadow(color: Palette.pageShadow, radius: 10, y: 3)
        .accessibilityElement(children: toast.actions.isEmpty ? .combine : .contain)
        .onHover { hovered = $0; hold() }
        .onChange(of: focusedAction) { _, _ in hold() }
        .onDisappear { model.holdToast(toast.id, false) }
    }

    private func hold() {
        guard !toast.actions.isEmpty else { return }
        model.holdToast(toast.id, hovered || focusedAction != nil)
    }

    /// A one-line toast is a capsule; one with a title or buttons (which may wrap) is a rounded
    /// rectangle, so its corners clear the text.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: toast.title == nil && toast.actions.isEmpty ? 18 : Metrics.cardRadius, style: .continuous)
    }

    private var pastel: Pastel {
        switch toast.kind {
        case .error: .pink
        case .warning: .yellow
        case .question: .lilac
        case .status: .mint
        case .plain: .cyan
        }
    }
}

/// Asks to save before closing a tab with unsaved changes.
struct UnsavedCloseAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let tab = model.pendingClose.flatMap { model.tab($0) }
        content.alert(
            String(localized: "Do you want to save the changes you made to “\(tab?.title ?? "")”?"),
            isPresented: Binding(get: { model.pendingClose != nil }, set: { if !$0 { model.pendingClose = nil } })
        ) {
            Button("Save") {
                if let tab, model.save(tab) { model.close(tab.id) }
                model.pendingClose = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Don’t Save", role: .destructive) {
                if let tab { model.close(tab.id) }
                model.pendingClose = nil
            }
            Button("Cancel", role: .cancel) { model.pendingClose = nil }
        } message: {
            Text("Your changes will be lost if you don’t save them.")
        }
    }
}

/// Asks for a document's password.
struct PasswordSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let prompt: AppModel.PasswordPrompt
    @State private var password = ""

    var body: some View {
        DialogScaffold(symbol: "lock", title: String(localized: "“\(prompt.url.lastPathComponent)” is protected"),
                       subtitle: String(localized: "Enter the document’s password to open it."), width: 400) {
            VStack(alignment: .leading, spacing: 8) {
                SecureField("Password", text: $password).textFieldStyle(.soft)
                if prompt.wrong {
                    Text("The password is not correct. Try again.")
                        .font(Typography.secondary).foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            DialogButtons(primaryTitle: String(localized: "Open"), primaryEnabled: !password.isEmpty,
                          cancel: { model.forgetAfterOpen(prompt.url); dismiss() },
                          primary: {
                              model.open(url: prompt.url, password: password)
                              dismiss()
                          })
        }
    }
}

/// The URLs a drop's item providers load, kept in drop order. The providers answer on background
/// queues, so the slots sit behind a lock.
private final class DroppedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [URL?]

    init(count: Int) { slots = Array(repeating: nil, count: count) }

    func set(_ index: Int, _ url: URL?) {
        lock.lock(); defer { lock.unlock() }
        if slots.indices.contains(index) { slots[index] = url }
    }

    var urls: [URL] {
        lock.lock(); defer { lock.unlock() }
        return slots.compactMap { $0 }
    }
}
