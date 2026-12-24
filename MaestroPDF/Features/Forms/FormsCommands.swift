import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Form filling, Prepare a form, Fields panel, field properties.

extension CommandRouter {
    static func registerFormsCommands(_ r: CommandRouter) {
        // Panels, canvas layer and dialogs.
        r.rightPanel(.fields) { AnyView(FieldsPanel()) }
        r.toolPanel("form") { AnyView(PrepareFormPanel()) }
        r.toolPanel("calculation_order") { AnyView(CalculationOrderPanel()) }
        r.pageOverlay("forms") { context in AnyView(FormPageLayer(context: context)) }
        r.dialog("form.field.properties") { AnyView(FieldPropertiesSheet()) }
        r.dialog("form.bulk_properties") { AnyView(SharedFieldPropertiesSheet()) }
        r.dialog("form.duplicate") { AnyView(DuplicateFieldSheet()) }
        FormKeys.install()

        // Commands (upstream `commands.rs::run_form_command`).
        r.on("form.fields") { m in
            if m.rightPanel != .fields { m.toggleRightPanel(.fields) }
        }
        r.on("form.calculation_order") { m in
            m.leftPanel = .calculationOrder
            m.leftOpen = true
            m.allToolsExpanded = false
            // The page edits the fields, so Preview ends.
            FormsStore.shared.preview = false
        }
        r.on("form.flatten") { m in
            guard let t = m.activeTab, FormActions.commitTyping(m, t) else { return }
            FormActions.edit(m, t) { try m.engine.formFlatten(document: t.id) }
        }
        r.on("form.clear") { m in
            guard let t = m.activeTab else { return }
            FormsStore.shared.state(t).focus = nil
            FormActions.edit(m, t) { try m.engine.formReset(document: t.id, names: nil) }
        }
        for (id, order) in [("form.tab_order.row", FormTabOrder.row), ("form.tab_order.column", .column), ("form.tab_order.structure", .structure)] {
            r.on(id) { m in
                guard let t = m.activeTab else { return }
                FormActions.edit(m, t) { try m.engine.formSetTabOrder(document: t.id, order: order) }
            }
        }
        r.on("form.import_data") { FormData.importData($0) }
        r.on("form.export_data") { FormData.exportData($0) }
        r.on("form.merge_data") { FormData.mergeData($0) }
        r.on("form.prepare") { m in
            m.selectTool("form")
            if m.rightPanel != .fields { m.toggleRightPanel(.fields) }
            // Like Acrobat, a document without fields gets them detected on the way in.
            if let t = m.activeTab, t.summary.formFieldCount == 0, t.summary.readOnlyReason == nil { detect(m) }
        }
        r.on("form.detect") { detect($0) }
        r.on("form.field.properties") { m in
            guard let t = m.activeTab, let s = FormsStore.shared.state(t).selected else { return }
            FormActions.openProperties(m, t, name: s.name, widget: s.widget)
        }
        for tool in FieldTools.all {
            r.on(tool.command) { m in
                m.quickTool = .field(tool.command)
                m.selectTool("form")
                FormsStore.shared.preview = false
                if let t = m.activeTab { FormsStore.shared.state(t).focus = nil }
                m.toast(String(localized: "Click on the page to add a \(tool.label.lowercased()), or drag to set its size"))
            }
        }
    }

    /// Prepare a form ▸ detect fields from the pages' blanks, lines and boxes.
    @MainActor
    fileprivate static func detect(_ m: AppModel) {
        guard let t = m.activeTab else { return }
        do {
            let result = try m.engine.formDetect(document: t.id)
            t.update(result.summary)
            m.refreshCommands()
            FormsStore.shared.state(t).invalidate()
            switch result.count {
            case 0: m.toast(String(localized: "No form fields were detected"))
            case 1: m.toast(String(localized: "Detected 1 form field"))
            default: m.toast(String(localized: "Detected \(result.count) form fields"))
            }
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }
}

/// Import, export and merge form data (upstream `workflows/files.rs`).
@MainActor
enum FormData {
    static func importData(_ m: AppModel) {
        guard let t = m.activeTab else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import data")
        panel.allowedContentTypes = ["xfdf", "fdf", "xml", "xdp", "csv", "txt"].compactMap { UTType(filenameExtension: $0) }
        panel.message = String(localized: "Comment and form data")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        FormActions.edit(m, t) { try m.engine.formImportData(document: t.id, path: url.path) }
    }

    static func exportData(_ m: AppModel) {
        guard let t = m.activeTab, FormActions.commitTyping(m, t) else { return }
        let stem = (t.title as NSString).deletingPathExtension
        let xfa = (try? m.engine.formIsXfa(document: t.id)) ?? false
        let panel = NSSavePanel()
        panel.title = String(localized: "Export form data")
        let kinds = xfa ? ["xml", "xdp", "xfdf", "fdf", "csv", "txt"] : ["xfdf", "fdf", "xml", "csv", "txt"]
        panel.allowedContentTypes = kinds.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = true
        panel.nameFieldStringValue = "\(stem).\(xfa ? "xml" : "xfdf")"
        if let dir = t.url?.deletingLastPathComponent() { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FormActions.commitTyping(m, t) else { return }
        do {
            try m.engine.formExportData(document: t.id, path: url.path)
            m.toast(String(localized: "Exported to \(url.path)"))
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }

    static func mergeData(_ m: AppModel) {
        let open = NSOpenPanel()
        open.title = String(localized: "Select data files to merge")
        open.message = String(localized: "Form data and PDF forms")
        open.allowsMultipleSelection = true
        open.allowedContentTypes = ["fdf", "xfdf", "pdf"].compactMap { UTType(filenameExtension: $0) }
        guard open.runModal() == .OK, !open.urls.isEmpty else { return }
        let save = NSSavePanel()
        save.title = String(localized: "Save the spreadsheet")
        save.allowedContentTypes = [UTType.commaSeparatedText]
        save.nameFieldStringValue = "report.csv"
        guard save.runModal() == .OK, let out = save.url else { return }
        do {
            let n = try formMergeDataFiles(paths: open.urls.map(\.path), output: out.path)
            m.toast(n == 1 ? String(localized: "Merged 1 file into \(out.path)") : String(localized: "Merged \(n) files into \(out.path)"))
        } catch {
            m.errorMessage = error.localizedDescription
        }
    }
}

/// ↑ / ↓ in a focused list box.
enum ListKeys {
    /// The value after one step up or down from the last selected option (the first when none),
    /// or `nil` when it doesn't move.
    static func step(_ f: FormFieldInfo, down: Bool) -> [String]? {
        guard !f.options.isEmpty else { return nil }
        let current = f.value.last.flatMap { v in f.options.firstIndex { $0.export == v } } ?? 0
        let next = down ? min(current + 1, f.options.count - 1) : max(current - 1, 0)
        guard next != current else { return nil }
        return [f.options[next].export]
    }
}

/// The page keys Forms takes while preparing a form (Delete, Escape, the arrows, ⌥↑/↓ in
/// Calculation order) and while a check box or radio button has the focus (Space, the arrows,
/// Tab, Escape). Only when no text field has the keyboard.
@MainActor
enum FormKeys {
    private static var monitor: Any?
    /// The model the key handler acts on (set by the page layer as it draws).
    static weak var model: AppModel?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consumed = MainActor.assumeIsolated { handle(event) }
            return consumed ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard let model = AppWindows.shared.model(for: event.window) ?? model, let window = event.window, window.isKeyWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSText), let tab = model.activeTab else { return false }
        let store = FormsStore.shared
        let state = store.state(tab)
        let flags = event.modifierFlags.intersection([.shift, .command, .option, .control])
        let arrows: [UInt16: CGSize] = [123: CGSize(width: -1, height: 0), 124: CGSize(width: 1, height: 0), 126: CGSize(width: 0, height: -1), 125: CGSize(width: 0, height: 1)]
        if store.isPreparing(model) {
            // Calculation order: ⌥↑ / ⌥↓ move the selected field.
            if model.leftPanel == .calculationOrder, flags == .option, event.keyCode == 126 || event.keyCode == 125,
               let name = state.selected?.name, let info = state.calculation(tab, engine: model.engine), info.editable,
               let k = info.rows.firstIndex(where: { $0.name == name }) {
                let to = event.keyCode == 126 ? k - 1 : k + 1
                guard info.rows.indices.contains(to) else { return true }
                var names = info.rows.map(\.name)
                names.insert(names.remove(at: k), at: to)
                FormActions.edit(model, tab) { try model.engine.formSetCalculationOrder(document: tab.id, names: names) }
                return true
            }
            guard let selected = state.selected else { return false }
            switch event.keyCode {
            case 51, 117:
                guard flags.isEmpty, state.permissions.canModify else { return false }
                FormActions.deleteSelected(model, tab)
                return true
            case 53:
                state.clearSelection()
                return true
            default:
                guard let d = arrows[event.keyCode], flags.isEmpty || flags == .shift, state.permissions.canModify else { return false }
                let step: CGFloat = flags == .shift ? 10 : 1
                let turns = ((tab.viewRotation % 4) + 4) % 4
                let page = tab.summary.pages.indices.contains(tab.currentPage) ? tab.summary.pages[tab.currentPage] : nil
                let g = FormGeometry(pageSize: CGSize(width: CGFloat(page?.width ?? 612), height: CGFloat(page?.height ?? 792)), quarterTurns: turns, scale: 1)
                let v = g.viewDelta(CGSize(width: d.width * step, height: d.height * step))
                FormActions.edit(model, tab) { try model.engine.formNudge(document: tab.id, name: selected.name, widget: UInt32(selected.widget), dx: Double(v.width), dy: Double(v.height)) }
                return true
            }
        }
        guard let focus = state.focus, let f = state.field(focus.name) else { return false }
        // Filling in: a focused list box. The arrows move the selection (one option), Escape
        // leaves it, Tab moves on (upstream `forms_ui::overlay`, List).
        if f.kind == .list {
            switch event.keyCode {
            case 53:
                state.focus = nil
                return true
            case 48:
                FormActions.tabToNext(model, tab, forward: !flags.contains(.shift))
                return true
            case 126 where flags.isEmpty, 125 where flags.isEmpty:
                guard let values = ListKeys.step(f, down: event.keyCode == 125) else { return true }
                FormActions.edit(model, tab) { try model.engine.formSetValue(document: tab.id, name: f.name, value: .choice(values: values)) }
                return true
            default:
                return false
            }
        }
        // Filling in: a focused check box or radio button.
        guard f.kind == .checkBox || f.kind == .radio else { return false }
        switch event.keyCode {
        case 49 where flags.isEmpty:
            // Space toggles a check box and selects a radio button, as in browsers: it never turns
            // the selected button off.
            if f.kind == .radio {
                FormActions.edit(model, tab) { try model.engine.formSelectRadio(document: tab.id, name: f.name, widget: UInt32(focus.widget)) }
            } else {
                FormActions.edit(model, tab) { try model.engine.formToggle(document: tab.id, name: f.name, widget: UInt32(focus.widget)) }
            }
            return true
        case 48:
            FormActions.tabToNext(model, tab, forward: !flags.contains(.shift))
            return true
        case 53:
            state.focus = nil
            return true
        case 123 where f.kind == .radio, 126 where f.kind == .radio:
            FormActions.stepRadio(model, tab, forward: false)
            return true
        case 124 where f.kind == .radio, 125 where f.kind == .radio:
            FormActions.stepRadio(model, tab, forward: true)
            return true
        default:
            return false
        }
    }
}
