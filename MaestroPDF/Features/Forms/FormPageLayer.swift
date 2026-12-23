import AppKit
import SwiftUI

/// Colours drawn on the page itself, which is paper white in either theme (the upstream app's constants).
enum FormPageColors {
    /// The in-place editor's background (upstream `FIELD_FILL`, the same in every theme).
    static let editorFill = Color(red: 1, green: 1, blue: 0xF4 / 255.0)
    /// Highlight fields: the tint and the outline of fillable fields; required ones are red.
    static let highlightTint = Color(red: 0x6E / 255.0, green: 0x8E / 255.0, blue: 0xF5 / 255.0).opacity(48 / 255.0)
    static let highlightStroke = Color(red: 0x6E / 255.0, green: 0x8E / 255.0, blue: 0xF5 / 255.0)
    static let requiredStroke = Color(red: 0xE3 / 255.0, green: 0x22 / 255.0, blue: 0x22 / 255.0)
    /// Prepare a form: Acrobat's light-blue field fill and the unselected outline.
    static let prepareFill = Color(red: 0.30, green: 0.58, blue: 0.94).opacity(0.35)
    static let prepareStroke = Color(white: 90 / 255.0)
    /// Calculation order on the page.
    static let linkOK = Color(red: 0x1B / 255.0, green: 0x63 / 255.0, blue: 0xE0 / 255.0)
    static let linkLate = Color(red: 0xA8 / 255.0, green: 0x64 / 255.0, blue: 0)
    static let linkLoop = Color(red: 0xC2 / 255.0, green: 0x26 / 255.0, blue: 0x2E / 255.0)
    static let step = Color(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x42 / 255.0)
}

/// Everything Forms draws over one page: field highlights and in-place filling, or, while a form
/// is prepared, the fields with their name tags, selection and handles; and the calculation order.
struct FormPageLayer: View {
    @Environment(AppModel.self) private var model
    let context: PageContext

    var body: some View {
        let tab = context.tab
        let store = FormsStore.shared
        let state = store.fresh(tab, engine: model.engine)
        let geometry = FormGeometry(context)
        let size = CGSize(width: context.pointSize.width * context.scale, height: context.pointSize.height * context.scale)
        let onPage = state.fields.flatMap { f in f.widgets.filter { $0.page.map(Int.init) == context.page && $0.view != nil }.map { (f, $0) } }
        ZStack(alignment: .topLeading) {
            if !onPage.isEmpty || store.fieldTool(model) != nil {
                if store.isPreparing(model) {
                    PrepareFieldsLayer(tab: tab, state: state, page: context.page, geometry: geometry, widgets: onPage, size: size)
                } else {
                    FillFieldsLayer(tab: tab, state: state, page: context.page, geometry: geometry, widgets: onPage)
                }
                if model.leftOpen, model.leftPanel == .calculationOrder, !store.preview {
                    CalculationOrderPageLayer(tab: tab, state: state, page: context.page, geometry: geometry, widgets: onPage, size: size)
                }
            }
            if let setup = store.tableSetup, setup.document == tab.id, Int(setup.draft.page) == context.page {
                TablePreview(setup: setup, geometry: geometry)
            }
            if let flash = state.flash, flash.page == context.page {
                let r = geometry.toOverlay(flash.rect).insetBy(dx: -3, dy: -3)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Palette.marker, lineWidth: 2)
                    .background(Palette.marker.opacity(0.18), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear { FormKeys.model = model }
        .onChange(of: tab.renderer.generation) { _, _ in
            if FillFieldsLayer.pageIsFresh(tab, context.page) { state.baked(page: context.page) }
        }
        .onContinuousHover { phase in
            guard model.leftOpen, model.leftPanel == .calculationOrder else { return }
            switch phase {
            case .active(let p): CalculationOrderPageLayer.hover(state, widgets: onPage, geometry: geometry, at: p)
            case .ended: CalculationOrderPageLayer.hover(state, widgets: onPage, geometry: geometry, at: nil)
            }
        }
    }
}

/// The Text Field Table being set up, on its page: its cells with their names, or a red outline
/// with why it can't be added (upstream `field_table_ui::paint_preview`).
private struct TablePreview: View {
    @Environment(AppModel.self) private var model
    let setup: FieldTableSetup
    let geometry: FormGeometry

    var body: some View {
        let layout = try? model.engine.formTableLayout(document: setup.document, draft: setup.draft)
        let r = setup.draft.rect
        let area = r.count == 4 ? geometry.toOverlay(FormViewRect(x: min(r[0], r[2]), y: min(r[1], r[3]), width: abs(r[2] - r[0]), height: abs(r[3] - r[1]))) : .zero
        ZStack(alignment: .topLeading) {
            if let layout, layout.cellsError == nil, layout.editError == nil {
                ForEach(Array(layout.cells.enumerated()), id: \.offset) { _, cell in
                    let c = geometry.toOverlay(cell.rect)
                    Rectangle().fill(FormPageColors.prepareFill)
                        .overlay(Rectangle().strokeBorder(Palette.marker, lineWidth: 1))
                        .overlay(Text(cell.name).font(.app(9)).foregroundStyle(.white).lineLimit(1).padding(.horizontal, 2).background(Color.black).clipped())
                        .frame(width: c.width, height: c.height)
                        .clipped()
                        .offset(x: c.minX, y: c.minY)
                }
            } else {
                Rectangle().strokeBorder(Palette.danger, lineWidth: 2)
                    .overlay(alignment: .topLeading) {
                        Text(layout?.editError ?? layout?.cellsError ?? "").font(Typography.secondary).foregroundStyle(Palette.danger).padding(4)
                    }
                    .frame(width: area.width, height: area.height)
                    .offset(x: area.minX, y: area.minY)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Filling in

struct FillFieldsLayer: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let page: Int
    let geometry: FormGeometry
    let widgets: [(FormFieldInfo, FormWidgetInfo)]

    var body: some View {
        let takesClicks = model.quickTool == .select
        ZStack(alignment: .topLeading) {
            if !state.unbaked.isEmpty, !Self.pageIsFresh(tab, page) {
                ForEach(Array(widgets.enumerated()), id: \.offset) { _, item in
                    if !item.1.hidden, let v = item.1.view, state.unbaked.contains(UnbakedKey(name: item.0.name, page: page)),
                       state.focus?.name != item.0.name || state.focus?.widget != Int(item.1.index) {
                        UnbakedFieldView(field: item.0, widget: item.1, rect: geometry.toOverlay(v), zoom: geometry.scale)
                    }
                }
            }
            if tab.fieldHighlights {
                ForEach(Array(widgets.enumerated()), id: \.offset) { _, item in
                    if !item.1.hidden, !item.1.readOnly, let v = item.1.view {
                        highlight(item.0, item.1, geometry.toOverlay(v))
                    }
                }
                .allowsHitTesting(false)
            }
            if takesClicks {
                ForEach(Array(widgets.enumerated()), id: \.offset) { _, item in
                    if !item.1.hidden, let v = item.1.view {
                        FieldHitView(tab: tab, state: state, field: item.0, widget: item.1, rect: geometry.toOverlay(v), geometry: geometry)
                    }
                }
            }
            if let focus = state.focus, let f = state.field(focus.name), f.widgets.indices.contains(focus.widget),
               let w = Optional(f.widgets[focus.widget]), w.page.map(Int.init) == page, let v = w.view {
                let r = geometry.toOverlay(v)
                Rectangle()
                    .strokeBorder(Palette.marker, lineWidth: 2)
                    .frame(width: r.width + 4, height: r.height + 4)
                    .offset(x: r.minX - 2, y: r.minY - 2)
                    .allowsHitTesting(false)
                FieldEditor(tab: tab, state: state, field: f, widget: w, rect: r, zoom: geometry.scale)
            }
        }
    }

    /// The page has a raster made since the last edit (older ones only stand in until it comes).
    static func pageIsFresh(_ tab: DocumentTab, _ page: Int) -> Bool {
        _ = tab.renderer.generation
        let prefix = "\(page)@"
        return tab.renderer.images.keys.contains { $0.hasPrefix(prefix) }
    }

    @ViewBuilder
    private func highlight(_ f: FormFieldInfo, _ w: FormWidgetInfo, _ r: CGRect) -> some View {
        let (width, colour) = f.required ? (2.0, FormPageColors.requiredStroke) : (1.0, FormPageColors.highlightStroke)
        if w.round {
            let d = min(r.width, r.height)
            Circle().fill(FormPageColors.highlightTint)
                .overlay(Circle().strokeBorder(colour, lineWidth: width))
                .frame(width: d, height: d)
                .offset(x: r.midX - d / 2, y: r.midY - d / 2)
        } else {
            RoundedRectangle(cornerRadius: 1, style: .continuous).fill(FormPageColors.highlightTint)
                .overlay(RoundedRectangle(cornerRadius: 1, style: .continuous).strokeBorder(colour, lineWidth: width))
                .frame(width: r.width, height: r.height)
                .offset(x: r.minX, y: r.minY)
        }
    }
}

/// One widget's click area while filling in: the cursor, the tooltip, the hover frame and what a
/// click does (upstream `forms_ui::page_input`).
struct FieldHitView: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let field: FormFieldInfo
    let widget: FormWidgetInfo
    let rect: CGRect
    let geometry: FormGeometry
    @State private var hovered = false

    var body: some View {
        let usable = isUsable
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .overlay {
                if hovered, field.fillable, state.focus?.name != field.name {
                    RoundedRectangle(cornerRadius: 1, style: .continuous).stroke(Palette.marker.opacity(0.8), lineWidth: 1)
                }
            }
            .frame(width: max(rect.width, 2), height: max(rect.height, 2))
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in click(at: location) }
            .onHover { inside in
                hovered = inside
                if inside {
                    (usable ? (field.kind == .text ? NSCursor.iBeam : NSCursor.pointingHand) : NSCursor.operationNotAllowed).push()
                } else {
                    NSCursor.pop()
                }
            }
            .help(field.tooltip?.trimmingCharacters(in: .whitespaces).isEmpty == false ? field.tooltip ?? "" : "")
            .accessibilityElement()
            .accessibilityLabel(Text(field.tooltip ?? field.name))
            .accessibilityValue(Text(field.displayValue))
            .accessibilityAddTraits(.isButton)
            .offset(x: rect.minX, y: rect.minY)
    }

    private var permissions: FormPermissions { state.permissions }

    /// Fillable, a push button with an action, or an empty signature field (upstream `usable`).
    private var isUsable: Bool {
        let pressable = field.kind == .pushButton && !field.readOnly && field.hasButtonAction
        return permissions.canFill && !widget.readOnly && (field.fillable || pressable || field.kind == .signature)
    }

    private func click(at location: CGPoint) {
        guard permissions.canFill else {
            model.toast(String(localized: "The document’s security settings don’t allow filling in form fields"))
            return
        }
        if field.readOnly || widget.readOnly {
            model.toast(String(localized: "\(field.name) is read-only"))
            return
        }
        let index = Int(widget.index)
        let same = state.focus?.name == field.name && state.focus?.widget == index
        switch field.kind {
        case .pushButton:
            guard FormActions.commitTyping(model, tab) else { return }
            FormActions.pressButton(model, tab, name: field.name)
        case .signature:
            guard FormActions.commitTyping(model, tab) else { return }
            FormActions.openSignatureField(model, tab, name: field.name)
        case .checkBox, .radio:
            if !same {
                guard FormActions.commitTyping(model, tab) else { return }
                state.focus = FieldFocus(name: field.name, widget: index, text: "")
            }
            FormActions.edit(model, tab) { try model.engine.formToggle(document: tab.id, name: field.name, widget: UInt32(index)) }
        case .text, .combo:
            if !same {
                guard FormActions.commitTyping(model, tab) else { return }
                state.focus = FieldFocus(name: field.name, widget: index, text: field.draftText, popupOpen: field.kind == .combo || field.dateFormat != nil)
            } else if field.kind == .combo {
                state.focus?.popupOpen.toggle()
            }
        case .list:
            guard FormActions.commitTyping(model, tab) else { return }
            state.focus = FieldFocus(name: field.name, widget: index, text: "")
            pickListRow(at: location)
        }
    }

    /// A click on a list box picks the option under it; ⌘ toggles one and Shift picks a range in a
    /// multiple-selection list.
    private func pickListRow(at location: CGPoint) {
        guard let v = widget.view else { return }
        let rotated = widget.rotation == 90 || widget.rotation == 270
        let heightPt = rotated ? max(widget.userRect[2] - widget.userRect[0], 1) : max(widget.userRect[3] - widget.userRect[1], 1)
        let zoom = Double(rect.height) / max(heightPt, 1)
        _ = v
        let yPt = Double(location.y) / max(zoom, 0.0001)
        let rows = widget.list ?? FormListRows(top: 0, inset: 2, row: 12 * 1.15, size: 12)
        let picked = field.value.compactMap { v in field.options.firstIndex { $0.export == v } }
        let top = ListRowsMath.topShowing(current: Int(rows.top), selected: picked, visible: ListRowsMath.visible(rows, height: heightPt), count: field.options.count)
        guard yPt >= rows.inset, rows.row > 0 else { return }
        let index = top + Int(((yPt - rows.inset) / rows.row).rounded(.down))
        guard field.options.indices.contains(index) else { return }
        let export = field.options[index].export
        let flags = NSEvent.modifierFlags
        var values: [String]
        if field.multiSelect, flags.contains(.command) || flags.contains(.control) {
            values = field.value
            if let i = values.firstIndex(of: export) { values.remove(at: i) } else { values.append(export) }
        } else if field.multiSelect, flags.contains(.shift), let last = field.value.last {
            let anchor = field.options.firstIndex { $0.export == last } ?? index
            values = field.options[min(anchor, index)...max(anchor, index)].map(\.export)
        } else {
            values = [export]
        }
        guard values != field.value else { return }
        FormActions.edit(model, tab) { try model.engine.formSetValue(document: tab.id, name: field.name, value: .choice(values: values)) }
    }
}

/// `pdfcraft_forms::appearance::ListRows` arithmetic, for clicks on a list box.
enum ListRowsMath {
    static func visible(_ r: FormListRows, height: Double) -> Int {
        guard height.isFinite, r.row > 0 else { return 1 }
        let rows = ((height - r.inset) / r.row).rounded(.down)
        return rows >= 1 ? Int(min(rows, 10_000)) : 1
    }

    static func topShowing(current: Int, selected: [Int], visible: Int, count: Int) -> Int {
        let visible = max(visible, 1)
        let lastTop = max(count - visible, 0)
        guard let first = selected.min(), let last = selected.max() else { return min(current, lastTop) }
        let top: Int
        if first >= current, last < current + visible {
            top = current
        } else if last - first >= visible || first < current {
            top = first
        } else {
            top = last - visible + 1
        }
        return min(max(top, 0), lastTop)
    }
}

// MARK: - Prepare a form

/// Fields as Prepare a form shows them, and the gestures that add, select, move and resize them
/// (upstream `prepare::page_input`, `paint_page`).
struct PrepareFieldsLayer: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    let state: FormDocState
    let page: Int
    let geometry: FormGeometry
    let widgets: [(FormFieldInfo, FormWidgetInfo)]
    let size: CGSize

    enum Grab: Equatable {
        case draw
        case select
        case field(WidgetKey, FieldDrag)
    }

    @State private var grab: Grab?
    @State private var start: CGPoint = .zero
    @State private var current: CGPoint = .zero
    @State private var pressed: (key: WidgetKey?, handle: (left: Bool, top: Bool)?)?
    @State private var lastClick: (key: WidgetKey, at: Date)?
    @State private var marqueeBefore: [WidgetKey]?

    var body: some View {
        let tool = FormsStore.shared.fieldTool(model)
        let allowed = state.permissions.canModify
        ZStack(alignment: .topLeading) {
            ForEach(Array(widgets.enumerated()), id: \.offset) { _, item in
                if let v = item.1.view {
                    fieldView(item.0, item.1, geometry.toOverlay(v))
                }
            }
            if let grab, grab == .draw || grab == .select {
                let r = CGRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(current.x - start.x), height: abs(current.y - start.y))
                    .intersection(CGRect(origin: .zero, size: size))
                if !r.isNull {
                    Rectangle().fill(FormPageColors.prepareFill)
                        .overlay(Rectangle().strokeBorder(Palette.marker, lineWidth: 1))
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(dragGesture(tool: tool), including: allowed ? .all : .subviews)
        .onHover { inside in
            if inside, tool != nil, allowed { NSCursor.crosshair.push() } else if !inside, tool != nil { NSCursor.pop() }
        }
    }

    // Drawing

    @ViewBuilder
    private func fieldView(_ f: FormFieldInfo, _ w: FormWidgetInfo, _ base: CGRect) -> some View {
        let key = WidgetKey(name: f.name, widget: Int(w.index))
        let isAnchor = state.selected == key
        let isAlso = state.also.contains(key)
        let r = liveRect(key, base)
        let zoom = min(max(geometry.scale, 0.5), 3)
        ZStack(alignment: .topLeading) {
            Rectangle().fill(FormPageColors.prepareFill)
                .overlay(Rectangle().strokeBorder(isAnchor || isAlso ? Palette.marker : FormPageColors.prepareStroke, lineWidth: isAlso ? 2 : 1))
                .frame(width: r.width, height: r.height)
            // The name tag: the full name, white on black (accent when selected), clipped to the field.
            Text(f.name)
                .font(.app(min(max(9 * zoom, 7), 13)))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(isAnchor ? Palette.marker : Color.black, in: RoundedRectangle(cornerRadius: 1, style: .continuous))
                .frame(width: r.width, height: r.height)
                .clipped()
            if isAnchor {
                Rectangle().strokeBorder(Palette.marker, lineWidth: 2)
                    .frame(width: r.width + 4, height: r.height + 4)
                    .offset(x: -2, y: -2)
                ForEach(Array(handles(CGRect(origin: .zero, size: r.size)).enumerated()), id: \.offset) { _, h in
                    Circle().fill(.white).overlay(Circle().stroke(Palette.marker, lineWidth: 1.5))
                        .frame(width: 7, height: 7)
                        .offset(x: h.point.x - 3.5, y: h.point.y - 3.5)
                }
            }
        }
        .frame(width: r.width, height: r.height, alignment: .topLeading)
        .offset(x: r.minX, y: r.minY)
        .help(f.name)
        .contextMenu { contextMenu(key) }
        .accessibilityElement()
        .accessibilityLabel(Text(f.name))
        .accessibilityAddTraits(isAnchor || isAlso ? [.isSelected, .isButton] : .isButton)
    }

    /// The rect a field is drawn at: moved or resized while it is dragged.
    private func liveRect(_ key: WidgetKey, _ base: CGRect) -> CGRect {
        if case .field(let k, let drag) = grab, k == key {
            let d = CGSize(width: current.x - start.x, height: current.y - start.y)
            return drag.apply(to: base, delta: d, keepRatio: NSEvent.modifierFlags.contains(.shift))
        }
        return base
    }

    private func handles(_ r: CGRect) -> [(point: CGPoint, left: Bool, top: Bool)] {
        [(CGPoint(x: r.minX, y: r.minY), true, true), (CGPoint(x: r.maxX, y: r.minY), false, true),
         (CGPoint(x: r.minX, y: r.maxY), true, false), (CGPoint(x: r.maxX, y: r.maxY), false, false)]
    }

    @ViewBuilder
    private func contextMenu(_ key: WidgetKey) -> some View {
        let several = state.isSelected(key) && !state.also.isEmpty
        let canModify = state.permissions.canModify
        if several {
            Menu("Align") {
                arrange("Left", .alignLeft, key)
                arrange("Right", .alignRight, key)
                arrange("Top", .alignTop, key)
                arrange("Bottom", .alignBottom, key)
                arrange("Center vertically", .alignCenterV, key)
                arrange("Center horizontally", .alignCenterH, key)
            }
            Menu("Distribute") {
                arrange("Horizontally", .distributeH, key)
                arrange("Vertically", .distributeV, key)
            }
            Menu("Set Fields to Same Size") {
                arrange("Height", .sameHeight, key)
                arrange("Width", .sameWidth, key)
                arrange("Both", .sameSize, key)
            }
            Divider()
        }
        Button("Properties…") {
            if several { state.makeAnchor(key) } else { state.select(key, extend: false) }
            FormActions.openProperties(model, tab, name: key.name, widget: key.widget)
        }
        Button("Duplicate…") {
            if several { state.makeAnchor(key) } else { state.select(key, extend: false) }
            FormsStore.shared.duplicateName = key.name
            model.activeDialog = "form.duplicate"
        }
        .disabled(!canModify)
        Divider()
        Button(several ? "Delete selected fields" : "Delete") {
            if several { state.makeAnchor(key) } else { state.select(key, extend: false) }
            FormActions.deleteSelected(model, tab)
        }
        .disabled(!canModify)
    }

    private func arrange(_ label: LocalizedStringKey, _ op: FormArrange, _ key: WidgetKey) -> some View {
        Button(label) {
            state.makeAnchor(key)
            guard let anchor = state.selected else { return }
            let others = state.also.map(\.record)
            FormActions.edit(model, tab) { try model.engine.formArrange(document: tab.id, anchor: anchor.record, others: others, op: op) }
        }
        .disabled(!state.permissions.canModify)
    }

    // Input

    /// The topmost thing under `p`: the selected field's corner handles, then a field.
    private func hit(_ p: CGPoint) -> (key: WidgetKey?, handle: (left: Bool, top: Bool)?) {
        if let sel = state.selected, let w = state.widget(sel), w.page.map(Int.init) == page, let v = w.view {
            let r = geometry.toOverlay(v)
            if let h = handles(r).first(where: { hypot($0.point.x - p.x, $0.point.y - p.y) <= 6 }) {
                return (sel, (h.left, h.top))
            }
        }
        for (f, w) in widgets {
            if let v = w.view, geometry.toOverlay(v).contains(p) { return (WidgetKey(name: f.name, widget: Int(w.index)), nil) }
        }
        return (nil, nil)
    }

    private func dragGesture(tool: FormFieldTool?) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if pressed == nil {
                    pressed = hit(value.startLocation)
                    start = value.startLocation
                }
                current = value.location
                guard grab == nil, hypot(value.translation.width, value.translation.height) >= 3, let press = pressed else { return }
                if tool != nil {
                    grab = .draw
                } else if let key = press.key, let h = press.handle {
                    grab = .field(key, .corner(left: h.left, top: h.top))
                } else if let key = press.key {
                    state.selected = key
                    if !state.also.isEmpty { state.also.removeAll { $0 == key } }
                    grab = .field(key, .move)
                } else {
                    marqueeBefore = state.selection
                    let flags = NSEvent.modifierFlags
                    if !flags.contains(.shift), !flags.contains(.command) { state.clearSelection() }
                    grab = .select
                }
            }
            .onEnded { value in
                defer { grab = nil; pressed = nil; marqueeBefore = nil }
                current = value.location
                guard let grab else {
                    click(at: value.location, press: pressed, tool: tool)
                    return
                }
                finish(grab, end: value.location, tool: tool)
            }
    }

    private func click(at p: CGPoint, press: (key: WidgetKey?, handle: (left: Bool, top: Bool)?)?, tool: FormFieldTool?) {
        if let tool {
            place(tool, rect: CGRect(origin: p, size: .zero), click: true)
            return
        }
        let flags = NSEvent.modifierFlags
        let extend = flags.contains(.shift) || flags.contains(.command)
        guard let key = press?.key else {
            if !extend { state.clearSelection() }
            return
        }
        if let last = lastClick, last.key == key, Date().timeIntervalSince(last.at) < NSEvent.doubleClickInterval, !extend {
            lastClick = nil
            if !state.isSelected(key) { state.select(key, extend: false) }
            FormActions.openProperties(model, tab, name: key.name, widget: key.widget)
            return
        }
        lastClick = (key, Date())
        state.select(key, extend: extend)
    }

    private func finish(_ grab: Grab, end: CGPoint, tool: FormFieldTool?) {
        let pageRect = CGRect(origin: .zero, size: size)
        let drawn = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(pageRect)
        switch grab {
        case .select:
            guard !drawn.isNull else { return }
            for (f, w) in widgets {
                guard let v = w.view, geometry.toOverlay(v).intersects(drawn) else { continue }
                let key = WidgetKey(name: f.name, widget: Int(w.index))
                if state.selected == nil { state.selected = key } else if !state.isSelected(key) { state.also.append(key) }
            }
        case .draw:
            guard let tool, !drawn.isNull else { return }
            place(tool, rect: drawn, click: drawn.width < 4 || drawn.height < 4)
        case .field(let key, let drag):
            guard let w = state.widget(key), let v = w.view else { return }
            let d = CGSize(width: end.x - start.x, height: end.y - start.y)
            guard hypot(d.width, d.height) >= 1 else { return }
            let r = drag.apply(to: geometry.toOverlay(v), delta: d, keepRatio: NSEvent.modifierFlags.contains(.shift))
            let rect = geometry.toView(r)
            FormActions.edit(model, tab) { try model.engine.formSetWidgetRect(document: tab.id, name: key.name, widget: UInt32(key.widget), rect: rect) }
        }
    }

    /// Add a field (or open the Text Field Table window), select it and go back to the Select tool.
    private func place(_ tool: FormFieldTool, rect: CGRect, click: Bool) {
        let view = geometry.toView(rect)
        model.quickTool = .select
        if tool == .textTable {
            FieldTableWindow.open(model: model, tab: tab, page: page, rect: view, click: click)
            return
        }
        let join = state.selected?.name
        do {
            let result = try model.engine.formAddField(document: tab.id, page: UInt32(page), rect: view, click: click, tool: tool, join: join)
            tab.update(result.summary)
            model.refreshCommands()
            state.invalidate()
            if let added = result.added { state.select(WidgetKey(name: added.name, widget: Int(added.widget)), extend: false) }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}
