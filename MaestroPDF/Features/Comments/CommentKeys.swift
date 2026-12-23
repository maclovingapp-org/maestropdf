import AppKit
import SwiftUI

/// The comment keys while no text field has the keyboard (upstream `comments::keys`,
/// `nudge_keys` and the click-point tools' keys): Escape steps back one level, Delete deletes
/// (or takes back the last corner), Return finishes connected lines, the arrows nudge, ⌘C and ⌘V
/// copy and paste comments.
@MainActor
enum CommentKeys {
    private static var monitor: Any?
    private static var rightMonitor: Any?
    private static weak var model: AppModel?

    static func install(_ model: AppModel) {
        self.model = model
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { handle(e) }
            return handled ? nil : event
        }
        rightMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { event in
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { rightClick(in: e.window) }
            return handled ? nil : event
        }
    }

    /// A right-click on a page, before its menu opens (upstream `comments::input`): copied
    /// comments on the pointer are let go (no menu); a comment under the pointer is selected
    /// first, unless it is already among the selected, so the menu acts on what is selected.
    static func rightClick(in window: NSWindow? = nil) -> Bool {
        // The window the event is in, when it is a document window.
        guard let model = AppWindows.shared.model(for: window) ?? model, model.activeDialog == nil, let actions = CommentActions(model) else { return false }
        return rightClick(model: model, actions: actions)
    }

    static func rightClick(model: AppModel, actions: CommentActions) -> Bool {
        let state = actions.state
        guard let h = state.hover else { return false }
        if case .place = state.gesture {
            state.gesture = nil
            return true
        }
        switch model.quickTool {
        case .select, .comment: break
        default: return false
        }
        guard let listing = actions.listing, !listing.hidden else { return false }
        let items = listing.items.filter { Int($0.page) == h.page && $0.isComment && $0.subtype != "Popup" }
        guard let a = CommentHoverTip.topItem(items, at: h.at) else { return false }
        let key = CommentKey(page: a.page, index: a.index)
        if !state.isSelected(key) { state.selectOnly(key) }
        state.reveal = true
        return false
    }

    /// Whether a text field or text view has the keyboard (the event belongs to it).
    private static var typing: Bool {
        guard let window = NSApp.keyWindow else { return true }
        if window.attachedSheet != nil { return true }
        return window.firstResponder is NSText || window.firstResponder is NSTextView
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard let model = AppWindows.shared.model(for: event.window) ?? model, !typing, let actions = CommentActions(model), model.activeDialog == nil else { return false }
        let state = actions.state
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch event.keyCode {
        case 53: // Escape: cancel the gesture, then deselect, then drop the tool.
            if state.gesture != nil {
                state.gesture = nil
                return true
            }
            if state.selected != nil {
                state.clearSelection()
                return true
            }
            if case .comment = model.quickTool {
                model.quickTool = .select
                return true
            }
            return false
        case 51, 117: // Delete, Forward Delete
            guard flags.isEmpty else { return false }
            if case .draw(_, let tool, var points) = state.gesture, tool.clicksPoints {
                points.removeLast()
                state.gesture = points.isEmpty ? nil : .draw(page: state.gesture?.page ?? 0, tool: tool, points: points)
                return true
            }
            guard state.selected != nil else { return false }
            actions.deleteSelected()
            return true
        case 36, 76: // Return, Enter
            guard case .draw(_, let tool, _) = state.gesture, tool.clicksPoints else { return false }
            finishDrawing(model)
            return true
        case 123, 124, 125, 126: // arrows
            guard state.selected != nil, !flags.contains(.option), !flags.contains(.control) else { return false }
            let step: Double = flags.contains(.command) || flags.contains(.shift) ? 10 : 1
            let (dx, dy): (Double, Double) = switch event.keyCode {
            case 123: (-step, 0)
            case 124: (step, 0)
            case 125: (0, step)
            default: (0, -step)
            }
            actions.nudge(dx: dx, dy: dy)
            return true
        default:
            break
        }
        guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if key == "c", state.selected != nil {
            return actions.copySelected()
        }
        if key == "v", actions.canPaste {
            actions.paste()
            return true
        }
        return false
    }

    /// Complete the connected lines, polygon or cloud being drawn.
    static func finishDrawing(_ model: AppModel) {
        guard let actions = CommentActions(model), case .draw(let page, let tool, let points) = actions.state.gesture, tool.clicksPoints else { return }
        actions.state.gesture = nil
        actions.addDrawn(page: page, tool: tool, points: points)
    }
}

/// The page's context menu (upstream `comments::context_menu`).
struct CommentContextMenu: View {
    let model: AppModel
    let tab: DocumentTab
    let page: Int
    let items: [CommentItem]

    private var actions: CommentActions { CommentActions(model: model, tab: tab) }
    private var state: CommentDocState { actions.state }

    /// The comment the menu is about: the one under the pointer, else the selected one.
    private var target: CommentItem? {
        if let h = state.hover, h.page == page {
            return CommentHoverTip.topItem(items, at: h.at)
        }
        return state.selected.flatMap { s in items.first { $0.page == s.page && $0.index == s.index } }
    }

    var body: some View {
        if case .draw(let pg, let tool, let points) = state.gesture, pg == page, tool.clicksPoints {
            Button("Complete") { CommentKeys.finishDrawing(model) }
                .disabled(points.count < (tool == .polyLine ? 2 : 3))
            Button("Undo last point") {
                var pts = points
                pts.removeLast()
                state.gesture = pts.isEmpty ? nil : .draw(page: pg, tool: tool, points: pts)
            }
            Button("Cancel drawing") { state.gesture = nil }
        } else if let a = target {
            commentItems(a)
            flatten
        } else {
            let allowed = actions.allowed
            Button("Add a sticky note here") {
                if let h = state.hover, h.page == page {
                    state.composer = CommentComposer(page: page, at: h.at, kind: .note, text: "")
                }
            }
            .disabled(!allowed)
            Button("Comments panel") { actions.openPanel() }
            flatten
        }
    }

    @ViewBuilder private var flatten: some View {
        if !(actions.listing?.items.isEmpty ?? true) {
            Divider()
            Button("Flatten comments") { actions.flatten() }
                .disabled(!(actions.listing?.canModify ?? false))
        }
    }

    @ViewBuilder private func commentItems(_ a: CommentItem) -> some View {
        let key = CommentKey(page: a.page, index: a.index)
        let allowed = actions.allowed
        let several = state.isSelected(key) ? state.selection.count - 1 : 0
        let select = { if !state.isSelected(key) { state.selectOnly(key) } }
        let thread = (actions.listing?.items ?? []).filter { $0.parent == key }
        let marked = CommentThreads.isMarked(thread)
        if let file = a.attachment {
            Button("Save attachment…") { actions.attachment(key, open: false) }
            if file.isPdf { Button("Open in a new tab") { actions.attachment(key, open: true) } }
            Divider()
        }
        Button("Edit text…") { actions.editOnPage(key) }.disabled(!allowed)
        Button("Reply") { select(); actions.openPanel() }.disabled(!allowed)
        Menu("Set status") {
            ForEach(CommentStatus.allCases, id: \.self) { s in
                Button(s.title) { actions.setStatus(key, s) }
            }
        }
        .disabled(!allowed)
        Menu("Colour") {
            ForEach(CommentSwatches.all, id: \.name) { swatch in
                Button {
                    select()
                    actions.colour(several > 0 ? state.selection : [key], swatch.color)
                } label: {
                    Label { Text(swatch.name) } icon: { SwatchImage(color: swatch.color) }
                }
            }
            Divider()
            Button("Other colour…") {
                select()
                let keys = several > 0 ? state.selection : [key]
                // the upstream app's inline picker and Apply, in a popover at the pointer once the menu closes.
                DispatchQueue.main.async {
                    HotbarPopover.show {
                        SwatchGrid(current: a.color, startsWithPicker: true) { c in
                            actions.colour(keys, c)
                            HotbarPopover.close()
                        }
                    }
                }
            }
        }
        .disabled(!allowed)
        Button(marked ? "Remove checkmark" : "Mark with checkmark") { actions.mark(key, !marked) }.disabled(!allowed)
        Button("Copy text") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(a.contents ?? "", forType: .string)
        }
        Divider()
        Button(several > 0 ? "Copy comments" : "Copy comment") { select(); actions.copySelected() }
            .keyboardShortcut("c")
        Button("Paste comments") {
            if let h = state.hover, h.page == page { actions.paste(at: (page, h.at)) } else { actions.paste(at: (page, ViewPoint(x: a.frame.x, y: a.frame.y))) }
        }
        .keyboardShortcut("v")
        .disabled(!allowed || !actions.canPaste)
        Divider()
        let deletes = a.deletable && (several == 0 || state.selection.allSatisfy { actions.item($0)?.deletable ?? false })
        Button(several > 0 ? "Delete comments" : "Delete") {
            if several > 0 { actions.deleteSelected() } else { actions.delete([key]) }
        }
        .disabled(!allowed || !deletes)
        Button("Make Current Properties Default") { actions.makeDefault(key) }.disabled(a.defaultTool == nil)
    }
}

/// A colour swatch for menus (menus draw images, not shapes).
struct SwatchImage: View {
    let color: CommentColor
    var body: some View {
        Image(nsImage: Self.image(color))
    }

    static func image(_ c: CommentColor, size: CGFloat = 12) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: 1).setFill()
            path.fill()
            NSColor.black.withAlphaComponent(0.2).setStroke()
            path.lineWidth = 1
            path.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The floating card for a new comment or an edit (upstream `comments/composer.rs`).
struct CommentComposerCard: View {
    let model: AppModel
    let tab: DocumentTab
    @FocusState private var focused: Bool

    private var state: CommentDocState { CommentsStore.shared.state(tab) }

    var body: some View {
        if let c = state.composer {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(CommentsStore.shared.author).font(Typography.bodyEmphasis).lineLimit(1).truncationMode(.middle)
                    Text(c.title).font(Typography.secondary).foregroundStyle(.secondary)
                }
                TextField(c.hint, text: Binding(get: { state.composer?.text ?? "" }, set: { state.composer?.text = $0 }), axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.soft)
                    .focused($focused)
                    .accessibilityLabel(c.hint)
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.command) || press.modifiers.contains(.control) else { return .ignored }
                        post()
                        return .handled
                    }
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { state.composer = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Post") { post() }
                        .buttonStyle(.pillPrimary)
                        .disabled(!c.canPost)
                }
            }
            .padding(12)
            .frame(width: 260)
            .onAppear { focused = true }
        }
    }

    private func post() {
        guard let c = state.composer, c.canPost else { return }
        state.composer = nil
        CommentActions(model: model, tab: tab).post(c)
    }
}

/// Threads: a comment's replies and its status and checkmark (upstream `comments_panel`).
enum CommentThreads {
    /// The latest checkmark reply says "Marked".
    static func isMarked(_ thread: [CommentItem]) -> Bool {
        thread.last(where: { $0.isMark })?.state == "Marked"
    }

    /// The latest status that is not a checkmark.
    static func status(_ thread: [CommentItem]) -> String? {
        thread.last(where: { !$0.isMark && $0.state != nil })?.state
    }
}
