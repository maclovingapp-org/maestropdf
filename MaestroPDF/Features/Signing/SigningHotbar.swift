import AppKit
import SwiftUI

/// The hotbar's Fill & Sign button and, while Add text or Date is active, its text controls
/// (upstream `hotbar.rs`: the fill flyout and `active_tool_controls`).
///
/// A click on the button picks the tool it shows; a second click (or a right-click) opens the
/// flyout: the six fill tools, then the saved signature and initials. Menus are native pop-up
/// menus at the pointer.
@MainActor
enum SigningHotbar {
    /// The comment swatches (upstream `comments::SWATCHES`), shared by the text colour menus.
    static let swatches: [(String, [Double])] = [
        (String(localized: "Yellow"), [1.0, 0.94, 0.0]), (String(localized: "Orange"), [1.0, 0.54, 0.0]),
        (String(localized: "Red"), [0.89, 0.13, 0.13]), (String(localized: "Pink"), [1.0, 0.37, 0.64]),
        (String(localized: "Purple"), [0.54, 0.25, 0.82]), (String(localized: "Blue"), [0.0, 0.47, 0.84]),
        (String(localized: "Light blue"), [0.36, 0.75, 0.98]), (String(localized: "Green"), [0.18, 0.62, 0.36]),
        (String(localized: "Gray"), [0.5, 0.5, 0.5]), (String(localized: "Black"), [0.0, 0.0, 0.0]),
    ]

    static func items(_ model: AppModel) -> [HotbarItem] {
        guard model.hasDocument else { return [] }
        let state = SigningState.shared
        let current = model.quickTool.fillTool
        let shown = current ?? state.lastTool
        let tip: String
        if current == nil, shown == .signature || shown == .initials {
            let initials = shown == .initials
            let what = initials ? String(localized: "initials") : String(localized: "signature")
            tip = state.saved(initials: initials) != nil ? String(localized: "Place saved \(what)") : String(localized: "Add \(what)")
        } else {
            tip = shown.label
        }
        var items = [HotbarItem(id: "fill_sign", symbol: Symbols.name(for: shown.icon), help: String(localized: "Fill & Sign: \(tip)"), isActive: current != nil, flyout: flyout(model)) {
            if current == nil {
                model.run(shown.command)
            } else {
                popUp(flyoutMenu(model))
            }
        }]
        if current == .text || current == .date {
            items += textControls(model)
        }
        return items
    }

    /// The flyout as plain choices (the hotbar's right-click menu).
    private static func flyout(_ model: AppModel) -> [HotbarItem] {
        let state = SigningState.shared
        let current = model.quickTool.fillTool
        var list = FillTool.allCases.filter { $0 != .signature && $0 != .initials }.map { tool in
            HotbarItem(id: "fill.\(tool.rawValue)", symbol: Symbols.name(for: tool.icon), help: tool.label, isActive: current == tool) { model.run(tool.command) }
        }
        for initials in [false, true] {
            let what = initials ? String(localized: "initials") : String(localized: "signature")
            let base = initials ? "sign.fill.initials" : "sign.fill.signature"
            if state.saved(initials: initials) != nil {
                list.append(HotbarItem(id: base, symbol: Symbols.name(for: "signature"), help: String(localized: "Place saved \(what)"), isActive: false) { model.run(base) })
                list.append(HotbarItem(id: "\(base).change", symbol: Symbols.name(for: "pencil"), help: String(localized: "Change \(what)"), isActive: false) { model.run("\(base).change") })
                list.append(HotbarItem(id: "\(base).remove", symbol: Symbols.name(for: "x"), help: String(localized: "Remove saved \(what)"), isActive: false) { model.run("\(base).remove") })
            } else {
                list.append(HotbarItem(id: base, symbol: Symbols.name(for: "plus"), help: String(localized: "Add \(what)"), isActive: false) { model.run(base) })
            }
        }
        return list
    }

    /// The flyout on a second click: the tools with a check on the active one, a separator, then
    /// the saved signature and initials with their previews.
    private static func flyoutMenu(_ model: AppModel) -> NSMenu {
        let state = SigningState.shared
        let menu = NSMenu()
        let current = model.quickTool.fillTool
        for tool in FillTool.allCases where tool != .signature && tool != .initials {
            let item = MenuAction.item(tool.label, symbol: Symbols.name(for: tool.icon)) { model.run(tool.command) }
            item.state = current == tool ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for initials in [false, true] {
            let what = initials ? String(localized: "initials") : String(localized: "signature")
            let base = initials ? "sign.fill.initials" : "sign.fill.signature"
            if let saved = state.saved(initials: initials) {
                let use = MenuAction.item(String(localized: "Place saved \(what)"), symbol: nil) { model.run(base) }
                use.image = preview(saved)
                use.state = current == (initials ? .initials : .signature) ? .on : .off
                menu.addItem(use)
                menu.addItem(MenuAction.item(String(localized: "Change \(what)"), symbol: Symbols.name(for: "pencil")) { model.run("\(base).change") })
                menu.addItem(MenuAction.item(String(localized: "Remove saved \(what)"), symbol: Symbols.name(for: "x")) { model.run("\(base).remove") })
            } else {
                menu.addItem(MenuAction.item(String(localized: "Add \(what)"), symbol: Symbols.name(for: "plus")) { model.run(base) })
            }
        }
        return menu
    }

    /// A saved signature on its white card, small enough for a menu.
    private static func preview(_ saved: SavedSignature) -> NSImage? {
        let view = SavedSignatureView(saved: saved, lineWidth: 1)
            .padding(4)
            .frame(width: 120, height: 36)
            .background(Palette.paper, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.black.opacity(0.15)))
        let renderer = ImageRenderer(content: view)
        // The menu pops up in the key window (`popUp`), so render at that window's scale.
        renderer.scale = NSApp.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage
    }

    // MARK: Text controls (Add text, Date)

    /// The selected comment, when it is typed Fill & Sign text the controls may restyle (upstream
    /// `selected_fill_text`): not locked, in a document that allows comments.
    static func selectedFillText(_ model: AppModel) -> SelectedFillText? {
        guard let tab = model.activeTab, let key = CommentsStore.shared.state(tab).selected else { return nil }
        _ = tab.revision // Restyled, undone or redone: read it again.
        guard let look = (try? model.engine.fillTextLookOf(document: tab.id, page: key.page, index: key.index)) ?? nil else { return nil }
        return SelectedFillText(tab: tab, key: key, look: look)
    }

    /// Change the selected Fill & Sign text's look (one undo step). Returns whether there was one.
    @discardableResult
    static func restyleSelected(_ model: AppModel, _ change: (inout FillTextLook) -> Void) -> Bool {
        guard let s = selectedFillText(model) else { return false }
        var look = s.look
        change(&look)
        model.applyEdit(s.tab) { try model.engine.fillRestyleText(document: s.tab.id, page: s.key.page, index: s.key.index, look: look) }
        return true
    }

    /// The text controls: colour and size set new text's and the selected text's; the border
    /// controls show and change the selected text's own border, or new text's when none is
    /// selected (upstream `fill_text_border_controls`).
    private static func textControls(_ model: AppModel) -> [HotbarItem] {
        let state = SigningState.shared
        let selected = selectedFillText(model)
        let border = selected.map { BorderLook(width: $0.look.borderWidth, color: $0.look.borderColor, shape: $0.look.borderShape) }
            ?? BorderLook(width: state.borderWidth, color: state.borderColor, shape: state.borderShape)
        var items = [
            // The text colour as a swatch (upstream `quick_bar_colour(app.fill_text_color)`).
            HotbarItem(id: "fill.colour", symbol: Symbols.name(for: "palette"), help: String(localized: "Colour"), isActive: false,
                       swatch: swatchColor(state.textColor)) {
                popUp(colourMenu(current: state.textColor, sameAsText: false) { picked in
                    guard let c = picked else { return }
                    state.textColor = c
                    restyleSelected(model) { $0.red = c[0]; $0.green = c[1]; $0.blue = c[2] }
                })
            },
            HotbarItem(id: "fill.size", symbol: Symbols.name(for: "a-large-small"), help: String(localized: "Font size"), isActive: false) {
                popUp(sizeMenu(model))
            },
            HotbarItem(id: "fill.border", symbol: Symbols.name(for: "square"), help: String(localized: "Border:"), isActive: border.width > 0) {
                popUp(borderMenu(model, current: border))
            },
        ]
        if border.width > 0 {
            // The border's own colour as a swatch, else the text's it follows ("Same as text").
            items.append(HotbarItem(id: "fill.border_colour", symbol: Symbols.name(for: "droplet"), help: String(localized: "Border colour"), isActive: false,
                                    swatch: swatchColor(borderSwatch(border: border, selected: selected, textColor: state.textColor))) {
                popUp(colourMenu(current: border.color, sameAsText: true) { picked in
                    if !restyleSelected(model, { $0.borderColor = picked }) { state.borderColor = picked }
                })
            })
            items.append(HotbarItem(id: "fill.border_shape", symbol: Symbols.name(for: "circle"), help: String(localized: "Border shape"), isActive: false) {
                popUp(shapeMenu(model, current: border))
            })
        }
        return items
    }

    /// The colour the border colour button shows: the border's own, else the colour of the text
    /// it follows (the selected text's, or new text's).
    static func borderSwatch(border: BorderLook, selected: SelectedFillText?, textColor: [Double]) -> [Double] {
        if let own = border.color { return own }
        if let look = selected?.look { return [look.red, look.green, look.blue] }
        return textColor
    }

    /// An sRGB triple as a hotbar swatch (`nil` for a malformed one, which shows the symbol).
    static func swatchColor(_ c: [Double]) -> Color? {
        guard c.count == 3 else { return nil }
        return Color(.sRGB, red: c[0], green: c[1], blue: c[2])
    }

    /// A text border: width (0: none), its own colour (`nil`: the text's) and shape.
    struct BorderLook: Equatable {
        var width: Double
        var color: [Double]?
        var shape: String
    }

    private static func colourMenu(current: [Double]?, sameAsText: Bool, pick: @escaping ([Double]?) -> Void) -> NSMenu {
        let menu = NSMenu()
        if sameAsText {
            let same = MenuAction.item(String(localized: "Same as text"), symbol: nil) { pick(nil) }
            same.state = current == nil ? .on : .off
            menu.addItem(same)
            menu.addItem(.separator())
        }
        for (name, c) in swatches {
            let item = MenuAction.item(name, symbol: nil) { pick(c) }
            item.image = swatch(c)
            item.state = current.map { zip($0, c).allSatisfy { abs($0 - $1) < 0.005 } } == true ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction.item(String(localized: "Other colour…"), symbol: nil) {
            ColourPanelBridge.shared.open(current: current ?? [0, 0, 0], pick: pick)
        })
        return menu
    }

    private static func swatch(_ c: [Double]) -> NSImage {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            path.fill()
            NSColor.black.withAlphaComponent(0.2).setStroke()
            path.stroke()
            return true
        }
        return image
    }

    /// The Font size slider. The size also applies to the selected Fill & Sign text, once when
    /// the menu closes, so a drag is one undo step and not one per tick (upstream #1274).
    private static func sizeMenu(_ model: AppModel) -> NSMenu {
        let state = SigningState.shared
        let menu = NSMenu()
        let title = NSMenuItem(title: String(localized: "Font size"), action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let item = NSMenuItem()
        let host = NSHostingView(rootView: FontSizeSlider())
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        item.view = host
        menu.addItem(item)
        let opened = state.textSize
        MenuClose.shared.watch(menu) {
            let size = state.textSize
            // Only a change made in this menu; the bridge skips a size the text already has.
            guard abs(size - opened) > 0.0005 else { return }
            restyleSelected(model) { $0.size = size }
        }
        return menu
    }

    private static func borderMenu(_ model: AppModel, current: BorderLook) -> NSMenu {
        let state = SigningState.shared
        let menu = NSMenu()
        for w in state.constants.textBorders {
            let label = w > 0 ? "\(w.formatted()) pt" : String(localized: "None")
            let item = MenuAction.item(label, symbol: nil) {
                // No border, no shape: an oval or a circle without its line would keep its box
                // grown around a shape that isn't drawn.
                let changed = restyleSelected(model) { look in
                    look.borderWidth = w
                    if w <= 0 { look.borderShape = "rectangle" }
                }
                if !changed {
                    state.borderWidth = w
                    if w <= 0 { state.borderShape = "rectangle" }
                }
            }
            item.state = abs(current.width - w) < 0.001 ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private static func shapeMenu(_ model: AppModel, current: BorderLook) -> NSMenu {
        let state = SigningState.shared
        let menu = NSMenu()
        for (id, label) in [("rectangle", String(localized: "Rectangle")), ("oval", String(localized: "Oval")), ("circle", String(localized: "Circle"))] {
            let item = MenuAction.item(label, symbol: nil) {
                if !restyleSelected(model, { $0.borderShape = id }) { state.borderShape = id }
            }
            item.state = current.shape == id ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    /// Show a menu at the pointer, as a pop-up from the hotbar button just clicked.
    static func popUp(_ menu: NSMenu) {
        guard let window = NSApp.keyWindow, let view = window.contentView else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            return
        }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        menu.popUp(positioning: nil, at: view.convert(inWindow, from: nil), in: view)
    }
}

/// The Font size slider inside its menu (4–300 pt, logarithmic as in upstream).
private struct FontSizeSlider: View {
    @State private var state = SigningState.shared
    var body: some View {
        SliderField(title: String(localized: "Font size"), value: $state.textSize,
                    range: Double(state.constants.minTextSize)...Double(state.constants.maxTextSize),
                    step: 0.5, unit: "pt", fractionDigits: 1, logarithmic: true)
            .padding(.horizontal, 14)
    }
}

/// An `NSMenuItem` that runs a closure.
final class MenuAction: NSObject {
    private let run: () -> Void
    private init(_ run: @escaping () -> Void) { self.run = run }
    @objc private func fire() { run() }

    @MainActor
    static func item(_ title: String, symbol: String?, _ run: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = MenuAction { MainActor.assumeIsolated { run() } }
        let item = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: "")
        item.target = target
        item.representedObject = target // keeps the target alive with the item
        if let symbol { item.image = NSImage.icon(symbol) }
        return item
    }
}

/// The selected Fill & Sign text and its look.
struct SelectedFillText {
    let tab: DocumentTab
    let key: CommentKey
    let look: FillTextLook
}

/// Runs a closure once when a pop-up menu closes.
@MainActor
final class MenuClose: NSObject, NSMenuDelegate {
    static let shared = MenuClose()
    private var pending: [ObjectIdentifier: () -> Void] = [:]

    func watch(_ menu: NSMenu, _ closed: @escaping @MainActor () -> Void) {
        pending[ObjectIdentifier(menu)] = closed
        menu.delegate = self
    }

    nonisolated func menuDidClose(_ menu: NSMenu) {
        let id = ObjectIdentifier(menu)
        // After the menu's own tracking, so the hotbar isn't redrawn mid-close.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let run = MenuClose.shared.pending.removeValue(forKey: id) else { return }
                run()
            }
        }
    }
}

/// The system colour panel for Other colour…, answering into one pick at a time.
@MainActor
final class ColourPanelBridge: NSObject {
    static let shared = ColourPanelBridge()
    private var pick: (([Double]?) -> Void)?

    func open(current: [Double], pick: @escaping ([Double]?) -> Void) {
        self.pick = pick
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.color = NSColor(srgbRed: current[0], green: current[1], blue: current[2], alpha: 1)
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        panel.orderFront(nil)
    }

    @objc private func changed(_ panel: NSColorPanel) {
        guard let c = panel.color.usingColorSpace(.sRGB) else { return }
        latest = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
        // A drag in the panel sends a colour per tick; each pick may restyle the selected text
        // (an undo step apiece), so only the colour it settles on is picked.
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let colour = self.latest else { return }
                self.pick?(colour)
            }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private var latest: [Double]?
    private var settle: DispatchWorkItem?
}
