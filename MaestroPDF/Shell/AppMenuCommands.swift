import SwiftUI

/// The native menu bar, built from the engine's command registry (the same table the in-window
/// command search uses), plus the standard app-level items.
struct AppMenuCommands: Commands {
    let windows: AppWindows
    /// Every item acts on the front window (Docs/MULTI-WINDOW.md).
    private var model: AppModel { windows.frontModel }
    @Environment(\.openWindow) private var openWindow

    /// Registry commands that belong to removed upstream branding.
    /// Registry commands the menu bar and ⌘K don't show: removed upstream branding, and items the
    /// native menus already provide (About, updates, Settings, Undo/Redo).
    static let hidden: Set<String> = ["help.discord", "help.app_page", "help.github", "help.website", "help.about", "help.check_updates", "app.preferences", "edit.undo", "edit.redo"]

    var body: some Commands {
        // The AppDelegate reopens the main window with this when it was closed (Dock click, Finder open).
        let _ = MainWindowOpener.capture { [openWindow] in openWindow(id: "main") }
        let _ = { windows.opener = { [openWindow] token in openWindow(id: "main", value: token) } }()
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.openDialog() }.keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(model.recentFiles) { file in
                    Button(file.name) { model.open(url: URL(fileURLWithPath: file.path)) }
                }
                if !model.recentFiles.isEmpty { Divider() }
                Button("Clear Menu") { model.clearRecent() }.disabled(model.recentFiles.isEmpty)
            }
            Button("Reopen Closed Tab") { model.run("app.reopen_closed") }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(model.closedTabs.isEmpty)
        }
        CommandGroup(replacing: .saveItem) {
            items(menu: "File", excluding: ["file.open", "file.open_recent", "file.clear_recent", "print.dialog"])
            RevertToMenu(model: model)
        }
        CommandGroup(after: .saveItem) {
            // File › Share: the system's share services for the open document.
            if let tab = model.activeTab {
                ShareLink(item: SharedDocument(engine: model.engine, id: tab.id, name: tab.title), preview: SharePreview(tab.title)) {
                    Text("Share")
                }
                Button("Email…") { EmailDocument.run(model) }
            }
        }
        CommandGroup(replacing: .printItem) {
            if let print = model.command("print.dialog") { item(print) }
        }
        CommandGroup(replacing: .undoRedo) {
            // While a text field is being edited, Undo/Redo belong to its text (M05).
            Button(model.activeTab?.summary.undoLabel.map { String(localized: "Undo \($0)") } ?? String(localized: "Undo")) {
                if TextEditing.handle(redo: false) { return }
                model.run("app.undo")
            }
            .keyboardShortcut("z")
            .disabled(!TextEditing.isEditing && (model.combineShowing ? !(model.home.combine.state?.canUndo ?? false) : model.activeTab?.summary.undoLabel == nil))
            Button(model.activeTab?.summary.redoLabel.map { String(localized: "Redo \($0)") } ?? String(localized: "Redo")) {
                if TextEditing.handle(redo: true) { return }
                model.run("app.redo")
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!TextEditing.isEditing && (model.combineShowing ? !(model.home.combine.state?.canRedo ?? false) : model.activeTab?.summary.redoLabel == nil))
        }
        // Cut/Copy/Paste/Delete/Select All go to the text being edited first, then to whatever the
        // context selects (Organize pages, a comment, edited content, page text), then the system.
        CommandGroup(replacing: .pasteboard) {
            pasteboardItem("Cut", "edit.cut", selector: #selector(NSText.cut(_:)), key: "x")
            pasteboardItem("Copy", "edit.copy", selector: #selector(NSText.copy(_:)), key: "c")
            pasteboardItem("Paste", "edit.paste", selector: #selector(NSText.paste(_:)), key: "v")
            pasteboardItem("Delete", "edit.delete", selector: #selector(NSText.delete(_:)), key: nil)
            pasteboardItem("Select All", "edit.select_all", selector: #selector(NSText.selectAll(_:)), key: "a")
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            items(menu: "Edit", excluding: ["edit.copy"])
        }
        CommandGroup(replacing: .sidebar) {}
        CommandGroup(before: .toolbar) {
            Button("Zoom In") { model.run("app.zoom_in") }.keyboardShortcut("=").disabled(!model.hasDocument)
            Button("Zoom Out") { model.run("app.zoom_out") }.keyboardShortcut("-").disabled(!model.hasDocument)
            Button("Actual Size") { model.run("app.actual_size") }.keyboardShortcut("1").disabled(!model.hasDocument)
            Button("Zoom to Page Level") { model.run("view.fit_one_page") }.keyboardShortcut("0").disabled(!model.hasDocument)
            Button("Fit Width") { model.run("app.fit_width") }.keyboardShortcut("2").disabled(!model.hasDocument)
            Divider()
            Button("Rotate View Clockwise") { model.run("app.rotate_view_cw") }.keyboardShortcut("=", modifiers: [.command, .shift]).disabled(!model.hasDocument)
            Button("Rotate View Counterclockwise") { model.run("app.rotate_view_ccw") }.keyboardShortcut("-", modifiers: [.command, .shift]).disabled(!model.hasDocument)
            Divider()
            Menu("Panels") {
                ForEach(RightPanel.allCases) { panel in
                    Button(panel.title) { model.toggleRightPanel(panel) }.disabled(!model.hasDocument)
                }
            }
            items(menu: "View", excluding: ["view.full_screen"])
            Divider()
        }
        CommandMenu("Go") {
            Button("Next Page") { model.run("app.next_page") }.keyboardShortcut(.downArrow, modifiers: [.command, .option]).disabled(!model.hasDocument)
            Button("Previous Page") { model.run("app.previous_page") }.keyboardShortcut(.upArrow, modifiers: [.command, .option]).disabled(!model.hasDocument)
            Button("First Page") { model.run("app.first_page") }.keyboardShortcut(.home, modifiers: []).disabled(!model.hasDocument || TextEditing.isEditing)
            Button("Last Page") { model.run("app.last_page") }.keyboardShortcut(.end, modifiers: []).disabled(!model.hasDocument || TextEditing.isEditing)
            Divider()
            // Compare: step through the differences.
            Button("Next Difference") { CompareActions.step(model, forward: true) }
                .keyboardShortcut("]", modifiers: [.command, .option]).disabled(!CompareActions.hasDifferences)
            Button("Previous Difference") { CompareActions.step(model, forward: false) }
                .keyboardShortcut("[", modifiers: [.command, .option]).disabled(!CompareActions.hasDifferences)
        }
        CommandMenu("Sign") {
            Menu("Fill & Sign") {
                ForEach(["sign.fill.text", "sign.fill.check", "sign.fill.cross", "sign.fill.dot", "sign.fill.line", "sign.fill.date", "sign.fill.signature", "sign.fill.initials"], id: \.self) { id in
                    if let command = model.command(id) { item(command) }
                }
            }
            ForEach(["sign.fill.signature.change", "sign.fill.initials.change", "sign.fill.signature.remove", "sign.fill.initials.remove"], id: \.self) { id in
                if let command = model.command(id) { item(command) }
            }
            Divider()
            ForEach(["sign.digital", "sign.certify", "sign.certify_invisible", "sign.validate", "sign.panel"], id: \.self) { id in
                if let command = model.command(id) { item(command) }
            }
        }
        CommandGroup(before: .windowList) {
            Button("Move Tab to New Window") { if let id = model.activeTabID { model.moveTabToNewWindow(id) } }
                .disabled(model.activeTabID == nil || model.tabs.count < 2)
            Button("Merge All Windows") { windows.mergeAll(into: model) }
                .disabled(windows.models.count < 2)
            Divider()
        }
        CommandMenu("Pages") {
            items(menu: "Pages", excluding: [])
        }
        CommandMenu("Tools") {
            ForEach(model.toolGroups, id: \.id) { group in
                Button(group.label) { model.selectTool(group.id) }
            }
        }
        CommandGroup(replacing: .help) {
            items(menu: "Help", excluding: [])
            Divider()
            Button("Acknowledgements") { openWindow(id: "acknowledgements") }
        }
    }

    private func pasteboardItem(_ title: LocalizedStringKey, _ id: String, selector: Selector, key: Character?) -> some View {
        let button = Button(title) {
            if TextEditing.isEditing || !model.router.handles(id) || !model.router.run(id, in: model) {
                NSApp.sendAction(selector, to: nil, from: nil)
            }
        }
        return Group {
            if let key { button.keyboardShortcut(KeyEquivalent(key)) } else { button }
        }
    }

    @ViewBuilder
    private func items(menu: String, excluding: Set<String>) -> some View {
        ForEach(model.commands.filter { $0.menu == menu && !excluding.contains($0.id) && !Self.hidden.contains($0.id) }, id: \.id) { command in
            item(command)
        }
    }

    @ViewBuilder
    private func item(_ command: CommandInfo) -> some View {
        let button = Button(command.label) { model.run(command.id) }
            .disabled(!model.isEnabled(command.id) || !model.router.handles(command.id))
        if let shortcut = command.shortcut, let key = Self.key(shortcut.key) {
            button.keyboardShortcut(key, modifiers: Self.modifiers(shortcut))
        } else {
            button
        }
    }

    static func key(_ name: String) -> KeyEquivalent? {
        switch name {
        case "Delete": return .delete
        case "Escape": return .escape
        case "Enter", "Return": return .return
        case "Tab": return .tab
        case "Space": return .space
        case "Left": return .leftArrow
        case "Right": return .rightArrow
        case "Up": return .upArrow
        case "Down": return .downArrow
        case "PageUp": return .pageUp
        case "PageDown": return .pageDown
        case "Home": return .home
        case "End": return .end
        default:
            guard name.count == 1, let c = name.lowercased().first else { return nil }
            return KeyEquivalent(c)
        }
    }

    static func modifiers(_ s: ShortcutInfo) -> EventModifiers {
        var m: EventModifiers = []
        if s.command { m.insert(.command) }
        if s.shift { m.insert(.shift) }
        if s.control { m.insert(.control) }
        return m
    }
}

/// Opens the main window from AppKit code (it only exists as a SwiftUI scene).
@MainActor
enum MainWindowOpener {
    private static var open: (() -> Void)?

    static func capture(_ action: @escaping () -> Void) { open = action }

    /// Shows the main window, opening it again if it was closed.
    static func show() {
        guard !AppModel.isTesting else { return }
        if let window = AppWindows.shared.frontModel.window.flatMap({ $0.isVisible ? $0 : nil })
            ?? NSApp.windows.first(where: { $0.title == "Maestro PDF" && $0.isVisible }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            open?()
        }
        NSApp.activate()
    }
}
