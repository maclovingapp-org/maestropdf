import AppKit
import SwiftUI

/// The hotbar's Comment, Highlight and Draw groups with their flyouts, and the active comment
/// tool's controls (upstream `hotbar.rs` and `comments/menu.rs quick_bar_controls`).
@MainActor
enum CommentHotbar {
    static func items(_ model: AppModel) -> [HotbarItem] {
        let store = CommentsStore.shared
        let active: CommentTool? = if case .comment(let id) = model.quickTool { CommentTool(command: id) } else { nil }
        var items: [HotbarItem] = []
        for (i, group) in CommentTool.groups.enumerated() {
            let shown = store.groupTool[i]
            let isActive = active.map { group.contains($0) } ?? false
            let flyout = group.map { t in
                HotbarItem(id: "flyout.\(t.command)", symbol: t.symbol, help: t.label, isActive: t == active) { model.run(t.command) }
            }
            // The first click runs the tool; clicking again while it is active opens the flyout.
            items.append(HotbarItem(id: "comment.group.\(i)", symbol: shown.symbol, help: shown.label, isActive: isActive, flyout: flyout) {
                if isActive { showFlyout(group, active: active, model) } else { model.run(shown.command) }
            })
        }
        if let tool = active { items += controls(tool, model) }
        return items
    }

    private static func controls(_ tool: CommentTool, _ model: AppModel) -> [HotbarItem] {
        let store = CommentsStore.shared
        let style = store.style(tool)
        var items: [HotbarItem] = []
        if tool.hasBorderColor {
            // A swatch of the border's own colour, else the text's (upstream `border_colour_button`).
            let border = borderShown(tool, model)
            items.append(HotbarItem(id: "comment.border", symbol: "square", help: String(localized: "Border colour"), isActive: false,
                                    swatch: (border.shown ?? border.text).swiftUI) {
                HotbarPopover.show { BorderColourPopover(tool: tool, model: model) }
            })
        }
        let pinned = store.pinned
        items.append(HotbarItem(id: "comment.pin", symbol: pinned ? "pin.fill" : "pin", help: pinned ? String(localized: "Keep tool selected: on") : String(localized: "Keep tool selected"), isActive: pinned) {
            store.pinned.toggle()
        })
        // The tool's colour as a swatch (upstream `quick_bar_colour`).
        items.append(HotbarItem(id: "comment.colour", symbol: "paintpalette", help: String(localized: "Colour"), isActive: false,
                                swatch: style.color.swiftUI) {
            HotbarPopover.show { ToolColourPopover(tool: tool, model: model) }
        })
        if tool.hasFill {
            // The fill colour as a swatch; no fill keeps the crossed-out square (upstream `fill_button`).
            items.append(HotbarItem(id: "comment.fill", symbol: style.fill == nil ? "square.slash" : "square.fill",
                                    help: style.fill == nil ? String(localized: "Fill colour: none") : String(localized: "Fill colour"), isActive: false,
                                    swatch: style.fill?.swiftUI) {
                HotbarPopover.show { FillPopover(tool: tool) }
            })
        }
        items.append(HotbarItem(id: "comment.opacity", symbol: Symbols.name(for: "blend"), help: String(localized: "Opacity"), isActive: false) {
            HotbarPopover.show { OpacityPopover(tool: tool) }
        })
        if tool.hasWidth {
            items.append(HotbarItem(id: "comment.width", symbol: Symbols.name(for: "sliders-horizontal"), help: String(localized: "Line thickness"), isActive: false) {
                HotbarPopover.show { WidthPopover(tool: tool) }
            })
        }
        return items
    }

    /// The border colour the hotbar shows and its popover marks: with a text box or callout this
    /// tool made selected (not locked), that comment's own (Comment Properties may have changed
    /// it), else the tool's. `shown` is `nil` for "Same as text"; `text` is the colour it follows
    /// then; `key` is the selected comment a pick restyles (upstream `active_tool_controls`).
    static func borderShown(_ tool: CommentTool, _ model: AppModel) -> (shown: CommentColor?, text: CommentColor, key: CommentKey?) {
        let style = CommentsStore.shared.style(tool)
        if let actions = CommentActions(model), actions.allowed, let key = actions.state.selected,
           let a = actions.item(key), !a.locked, a.defaultTool == tool,
           let props = (try? model.engine.commentDefaultFrom(document: actions.tab.id, key: key)) ?? nil {
            return (props.borderColor, props.color ?? style.color, key)
        }
        return (style.borderColor, style.color, nil)
    }

    /// The flyout as a menu at the pointer, the active tool checked.
    private static func showFlyout(_ group: [CommentTool], active: CommentTool?, _ model: AppModel) {
        let menu = NSMenu()
        for t in group {
            let item = NSMenuItem(title: t.label, action: #selector(FlyoutTarget.run(_:)), keyEquivalent: "")
            item.target = FlyoutTarget.shared
            item.representedObject = t.command
            item.image = NSImage.icon(t.symbol)
            item.state = t == active ? .on : .off
            menu.addItem(item)
        }
        FlyoutTarget.shared.model = model
        guard let (view, point) = HotbarPopover.pointer() else { return }
        menu.popUp(positioning: nil, at: point, in: view)
    }

    @MainActor private final class FlyoutTarget: NSObject {
        static let shared = FlyoutTarget()
        weak var model: AppModel?
        @objc func run(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? String { model?.run(id) }
        }
    }
}

/// A popover opened from a hotbar button, to the right of the pointer.
@MainActor
enum HotbarPopover {
    private static var current: NSPopover?

    static func pointer() -> (NSView, NSPoint)? {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let content = window.contentView else { return nil }
        let loc = NSApp.currentEvent?.window === window ? (NSApp.currentEvent?.locationInWindow ?? window.mouseLocationOutsideOfEventStream) : window.mouseLocationOutsideOfEventStream
        return (content, content.convert(loc, from: nil))
    }

    static func show<V: View>(@ViewBuilder _ content: () -> V) {
        current?.close()
        guard let (view, p) = pointer() else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: content().padding(12).fixedSize().appStyle())
        popover.show(relativeTo: NSRect(x: p.x + 10, y: p.y - 1, width: 2, height: 2), of: view, preferredEdge: .maxX)
        current = popover
    }

    static func close() { current?.close() }
}

// MARK: - Popovers

/// Ten swatches in two rows of five, a "+" for Other colour… in the first row, and the recent
/// custom colours (upstream `swatch_grid`).
struct SwatchGrid: View {
    let current: CommentColor?
    let pick: (CommentColor) -> Void
    @State private var other: Bool
    @State private var custom: Color

    /// `startsWithPicker`: Other colour… is already open (the page menu's Other colour…).
    init(current: CommentColor?, startsWithPicker: Bool = false, pick: @escaping (CommentColor) -> Void) {
        self.current = current
        self.pick = pick
        _other = State(initialValue: startsWithPicker)
        _custom = State(initialValue: current?.swiftUI ?? .black)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    ForEach(CommentSwatches.all.prefix(5), id: \.name) { swatch($0.color, $0.name) }
                    Button { other.toggle(); custom = current?.swiftUI ?? .black } label: {
                        Image(icon: "plus").font(.system(size: 9, weight: .semibold))
                            .frame(width: 18, height: 18)
                            .overlay { RainbowRing() }
                            .padding(2)
                            .overlay(Circle().strokeBorder(other ? Palette.accent : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                    .help("Other colour…")
                    .accessibilityLabel("Other colour…")
                }
                GridRow {
                    ForEach(CommentSwatches.all.suffix(5), id: \.name) { swatch($0.color, $0.name) }
                }
            }
            let recent = CommentsStore.shared.recentColors
            if !recent.isEmpty {
                Text("Recent colours").font(Typography.secondary).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(Array(recent.enumerated()), id: \.offset) { _, c in swatch(c, c.hex) }
                }
            }
            if other {
                HStack(spacing: 8) {
                    ColorPicker("Other colour…", selection: $custom, supportsOpacity: false).labelsHidden()
                    Button("Apply") {
                        let c = CommentColor(NSColor(custom))
                        CommentsStore.shared.rememberColor(c)
                        other = false
                        pick(c)
                    }
                }
            }
        }
    }

    private func swatch(_ c: CommentColor, _ name: String) -> some View {
        let on = current.map { CommentSwatches.same($0, c) } ?? false
        return Button { pick(c) } label: {
            ColorOrb(color: c.swiftUI, isOn: on)
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
    }
}

private struct ToolColourPopover: View {
    let tool: CommentTool
    let model: AppModel
    var body: some View {
        SwatchGrid(current: CommentsStore.shared.style(tool).color) { c in
            CommentsStore.shared.setStyle(tool) { $0.color = c }
            // The selected comments this tool made take the colour too (locked ones keep theirs).
            if let actions = CommentActions(model), actions.allowed {
                let keys = actions.state.selection.filter { k in
                    guard let a = actions.item(k), !a.locked, let made = a.defaultTool else { return false }
                    return made == tool || (made == .line && tool == .arrow)
                }
                actions.colour(keys, c)
            }
            HotbarPopover.close()
        }
    }
}

private struct FillPopover: View {
    let tool: CommentTool
    var body: some View {
        let fill = CommentsStore.shared.style(tool).fill
        VStack(alignment: .leading, spacing: 8) {
            Text("Fill colour").font(Typography.sectionHeading)
            Button { set(nil) } label: {
                Label("No fill", icon: fill == nil ? "checkmark" : "square.slash")
            }
            .buttonStyle(.borderless)
            SwatchGrid(current: fill) { set($0) }
        }
    }

    private func set(_ c: CommentColor?) {
        CommentsStore.shared.setStyle(tool) { $0.fill = c }
        HotbarPopover.close()
    }
}

private struct BorderColourPopover: View {
    let tool: CommentTool
    let model: AppModel
    var body: some View {
        // The selected comment's border when the button shows it (upstream passes `shown`).
        let shown = CommentHotbar.borderShown(tool, model).shown
        VStack(alignment: .leading, spacing: 8) {
            Text("Border colour").font(Typography.sectionHeading)
            Button { set(nil) } label: {
                Label("Same as text", icon: shown == nil ? "checkmark" : "textformat")
            }
            .buttonStyle(.borderless)
            SwatchGrid(current: shown) { set($0) }
        }
    }

    private func set(_ c: CommentColor?) {
        let key = CommentHotbar.borderShown(tool, model).key
        CommentsStore.shared.setStyle(tool) { $0.borderColor = c }
        // The selected text box or callout this tool made takes it too.
        if let key, let tab = model.activeTab {
            CommentsStore.shared.apply(model, tab) { try model.engine.setCommentBorderColor(document: tab.id, key: key, color: c) }
        }
        HotbarPopover.close()
    }
}

private struct OpacityPopover: View {
    let tool: CommentTool
    @State private var percent: Double = 100
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Opacity").font(Typography.sectionHeading)
            SliderField(title: String(localized: "Opacity"), value: $percent, range: 10...100, step: 1, unit: "%")
                .frame(width: 230)
        }
        .onAppear { percent = (CommentsStore.shared.style(tool).opacity * 100).rounded() }
        .onChange(of: percent) { _, p in
            // The whole comment's: its fill and text take it too.
            CommentsStore.shared.setStyle(tool) { s in
                s.opacity = p / 100
                s.fillOpacity = nil
                s.textOpacity = nil
            }
        }
    }
}

private struct WidthPopover: View {
    let tool: CommentTool
    @State private var width: Double = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Line thickness").font(Typography.sectionHeading)
            SliderField(title: String(localized: "Line thickness"), value: $width, range: tool.minWidth...100, step: 0.5,
                        unit: "pt", fractionDigits: 1)
                .frame(width: 236)
        }
        .onAppear { width = CommentsStore.shared.style(tool).width }
        .onChange(of: width) { _, w in CommentsStore.shared.setStyle(tool) { $0.width = w } }
    }
}
