import AppKit
import Observation
import SwiftUI

/// The field being filled in (upstream `forms_ui::Focus`).
struct FieldFocus: Equatable {
    var name: String
    var widget: Int
    /// What is typed (text, date and editable combo fields).
    var text: String
    /// Select the whole value when the editor opens (entered with Tab).
    var selectAll = false
    /// A combo box's list or a date field's calendar is showing.
    var popupOpen = false
}

/// A field on a page whose raster doesn't show its value yet.
struct UnbakedKey: Hashable {
    var name: String
    var page: Int
}

/// A field selected while preparing a form: a field and one of its widgets.
struct WidgetKey: Hashable {
    var name: String
    var widget: Int

    var record: FormWidgetKey { FormWidgetKey(name: name, widget: UInt32(widget)) }
}

/// Forms state for one open document: the fields as last read, the Prepare a form selection, the
/// field being filled in and what the Calculation order page shows.
@MainActor
@Observable
final class FormDocState {
    let id: UInt64
    private(set) var fields: [FormFieldInfo] = []
    private(set) var readRevision = -1
    private var hasRead = false
    /// Fields whose value changed and whose page raster isn't redrawn yet (upstream `unbaked`).
    var unbaked: Set<UnbakedKey> = []
    private(set) var permissions = FormPermissions(editable: false, canFill: false, canModify: false)

    // Prepare a form
    var selected: WidgetKey?
    var also: [WidgetKey] = []
    // Filling in
    var focus: FieldFocus?
    /// A field flashed on the page from the Fields panel: page, view rect, when.
    var flash: (page: Int, rect: FormViewRect, at: Date)?
    // Calculation order
    var calcHoverRow: (name: String, object: UInt64)?
    var calcHoverPage: (name: String, object: UInt64)?
    var hideLinks = false
    private(set) var calc: FormCalcInfo?
    private var calcRevision = -1

    init(id: UInt64) { self.id = id }

    /// Read the fields again if the document changed since they were read.
    func refresh(_ tab: DocumentTab, engine: Engine) {
        guard readRevision != tab.revision else { return }
        readRevision = tab.revision
        let before = fields
        fields = (try? engine.formFields(document: tab.id)) ?? []
        if hasRead { unbaked.formUnion(Self.changedValues(before, fields)) }
        hasRead = true
        permissions = (try? engine.formPermissions(document: tab.id)) ?? FormPermissions(editable: false, canFill: false, canModify: false)
        // The selection keeps only widgets that still exist (upstream `prepare::after_refresh`).
        let exists: (WidgetKey) -> Bool = { key in self.fields.contains { $0.name == key.name && key.widget < $0.widgets.count } }
        also.removeAll { !exists($0) }
        if let s = selected, !exists(s) { selected = also.isEmpty ? nil : also.removeFirst() }
        if let f = focus, !fields.contains(where: { $0.name == f.name }) { focus = nil }
    }

    /// Force a re-read on next access (after a change that doesn't bump the tab's revision).
    func invalidate() { readRevision = -1; calcRevision = -1 }

    /// The (field, page) pairs whose value differs between two readings of the form, new fields
    /// included: their pages' rasters still show the old value (upstream `form_edit_pages`).
    static func changedValues(_ before: [FormFieldInfo], _ after: [FormFieldInfo]) -> Set<UnbakedKey> {
        var out = Set<UnbakedKey>()
        for f in after {
            let old = before.first { $0.name == f.name }
            guard old == nil || old?.value != f.value else { continue }
            for w in f.widgets { if let p = w.page { out.insert(UnbakedKey(name: f.name, page: Int(p))) } }
        }
        return out
    }

    /// The page's raster arrived: its fields are drawn from it again.
    func baked(page: Int) {
        guard unbaked.contains(where: { $0.page == page }) else { return }
        unbaked = unbaked.filter { $0.page != page }
    }

    func calculation(_ tab: DocumentTab, engine: Engine) -> FormCalcInfo? {
        if calcRevision != tab.revision || calc == nil {
            calcRevision = tab.revision
            calc = try? engine.formCalculationOrder(document: tab.id)
        }
        return calc
    }

    func field(_ name: String) -> FormFieldInfo? { fields.first { $0.name == name } }

    func widget(_ key: WidgetKey) -> FormWidgetInfo? {
        guard let f = field(key.name), f.widgets.indices.contains(key.widget) else { return nil }
        return f.widgets[key.widget]
    }

    // Selection (upstream `PrepareView::select`).

    var selection: [WidgetKey] { (selected.map { [$0] } ?? []) + also }

    /// Unique field names: several widgets of one radio group still edit one field.
    var selectedNames: [String] {
        var names: [String] = []
        for key in selection where !names.contains(key.name) { names.append(key.name) }
        return names
    }

    func isSelected(_ key: WidgetKey) -> Bool { selected == key || also.contains(key) }

    func select(_ key: WidgetKey, extend: Bool) {
        if !extend || selected == nil {
            selected = key
            also.removeAll()
        } else if selected == key {
            selected = also.isEmpty ? nil : also.removeFirst()
        } else if let i = also.firstIndex(of: key) {
            also.remove(at: i)
        } else {
            also.append(key)
        }
    }

    func clearSelection() {
        selected = nil
        also.removeAll()
    }

    /// A right-click on a field makes it the anchor of the selection (upstream `prepare::context`).
    func makeAnchor(_ key: WidgetKey) {
        if let i = also.firstIndex(of: key) {
            also.remove(at: i)
            if let old = selected { also.append(old) }
            selected = key
        } else if selected != key {
            selected = key
            also.removeAll()
        }
    }
}

/// The Text Field Table being set up: its page, its table and the document generation it belongs to.
struct FieldTableSetup {
    var document: UInt64
    var revision: Int
    var draft: FormTableDraft
}

/// Forms state shared by the views of this area. One per app (feature areas can't add stored
/// properties to the shell's model, so this keeps them, keyed by document).
@MainActor
@Observable
final class FormsStore {
    static let shared = FormsStore()

    private var docs: [UInt64: FormDocState] = [:]
    /// Prepare a form ▸ Preview: fill the form as a reader would.
    var preview = false
    // Dialog drafts
    var propertiesOriginal: FormFieldDraft?
    var propertiesDraft: FormFieldDraft?
    var propertiesTab: FieldPropertiesTab = .general
    var bulkDraft: FormBulkDraft?
    var bulkError: String?
    var duplicateName: String?
    var tableSetup: FieldTableSetup?
    /// Documents already told that a runaway script turned their form's scripts off.
    var scriptsOffNoted: Set<UInt64> = []

    func state(_ tab: DocumentTab) -> FormDocState {
        if let s = docs[tab.id] { return s }
        let s = FormDocState(id: tab.id)
        docs[tab.id] = s
        return s
    }

    /// The state with fields fresh for the tab's current revision.
    func fresh(_ tab: DocumentTab, engine: Engine) -> FormDocState {
        let s = state(tab)
        s.refresh(tab, engine: engine)
        return s
    }

    func forget(_ id: UInt64) {
        docs[id] = nil
        scriptsOffNoted.remove(id)
    }

    /// Fields are being edited: Prepare a form or its Calculation order is open, or a field tool is
    /// picked, unless the form is being previewed (upstream `is_preparing`).
    func isPreparing(_ model: AppModel) -> Bool {
        let panelOpen = model.leftOpen && (model.leftPanel == .tool("form") || model.leftPanel == .calculationOrder)
        return (panelOpen || fieldTool(model) != nil) && !preview
    }

    /// The field tool picked, if any.
    func fieldTool(_ model: AppModel) -> FormFieldTool? {
        if case .field(let command) = model.quickTool { return FieldTools.tool(for: command) }
        return nil
    }
}

/// The Add form components tools (upstream `FieldTool`).
enum FieldTools {
    static let all: [(command: String, tool: FormFieldTool, label: String)] = [
        ("form.add.text", .text, "Text field"),
        ("form.add.text_table", .textTable, "Text field table"),
        ("form.add.checkbox", .checkBox, "Checkbox"),
        ("form.add.radio", .radio, "Radio button"),
        ("form.add.combo", .combo, "Drop-down list"),
        ("form.add.list", .list, "List box"),
        ("form.add.button", .button, "Button"),
        ("form.add.image", .image, "Image field"),
        ("form.add.date", .date, "Date field"),
        ("form.add.signature", .signature, "Digital signature"),
    ]

    static func tool(for command: String) -> FormFieldTool? { all.first { $0.command == command }?.tool }
    static func label(for command: String) -> String? { all.first { $0.command == command }?.label }
}

/// Field kinds as the Fields panel and dialogs show them.
extension FormFieldType {
    /// The Fields panel's kind icon (a Lucide name, mapped by `Symbols`).
    var icon: String {
        switch self {
        case .text: "text-cursor-input"
        case .checkBox: "check-circle-2"
        case .radio: "circle"
        case .pushButton: "square"
        case .combo: "chevron-down"
        case .list: "list"
        case .signature: "signature"
        }
    }

    /// Field Properties' title (upstream `FieldDraft::title`).
    var propertiesTitle: String {
        switch self {
        case .text: String(localized: "Text field properties")
        case .checkBox: String(localized: "Check box properties")
        case .radio: String(localized: "Radio button properties")
        case .combo: String(localized: "Dropdown properties")
        case .list: String(localized: "List box properties")
        case .pushButton: String(localized: "Button properties")
        case .signature: String(localized: "Digital signature properties")
        }
    }
}

/// Field-flag bits (ISO 32000-2 Tables 226, 228, 229, 231), as `pdfcraft_forms::flags`.
enum FieldFlag {
    static let readOnly: UInt32 = 1
    static let required: UInt32 = 1 << 1
    static let multiline: UInt32 = 1 << 12
    static let password: UInt32 = 1 << 13
    static let noToggleToOff: UInt32 = 1 << 14
    static let edit: UInt32 = 1 << 18
    static let sort: UInt32 = 1 << 19
    static let fileSelect: UInt32 = 1 << 20
    static let multiSelect: UInt32 = 1 << 21
    static let doNotSpellCheck: UInt32 = 1 << 22
    static let doNotScroll: UInt32 = 1 << 23
    static let comb: UInt32 = 1 << 24
    static let richText: UInt32 = 1 << 25
    static let radiosInUnison: UInt32 = 1 << 25
    static let commitOnSelChange: UInt32 = 1 << 26
}

// MARK: - Actions shared by the panels, the canvas and the commands

@MainActor
enum FormActions {
    /// Run an engine edit for the active document and refresh the forms state.
    static func edit(_ model: AppModel, _ tab: DocumentTab, _ body: () throws -> DocumentSummary) {
        model.applyEdit(tab, body)
        FormsStore.shared.state(tab).invalidate()
    }

    /// Commit what is typed in the focused field. `false` when the field refused it (the editor
    /// stays open, as the upstream app's `commit_form_typing`).
    @discardableResult
    static func commitTyping(_ model: AppModel, _ tab: DocumentTab) -> Bool {
        let state = FormsStore.shared.state(tab)
        guard let focus = state.focus, let f = state.field(focus.name) else { return true }
        let value: FormValue?
        switch f.kind {
        case .text where (f.value.first ?? "") != focus.text: value = .text(text: focus.text)
        case .combo where f.editableCombo && focus.text != f.draftText && f.value.first != focus.text:
            value = .choice(values: focus.text.isEmpty ? [] : [focus.text])
        default: value = nil
        }
        guard let value else {
            state.focus = nil
            return true
        }
        do {
            let summary = try model.engine.formSetValue(document: tab.id, name: f.name, value: value)
            tab.update(summary)
            model.refreshCommands()
            state.invalidate()
            state.focus = nil
            return true
        } catch {
            model.errorMessage = error.localizedDescription
            return false
        }
    }

    /// Open Field Properties for a field, or Shared Field Properties when several are selected.
    static func openProperties(_ model: AppModel, _ tab: DocumentTab, name: String, widget: Int, tab start: FieldPropertiesTab = .general) {
        let store = FormsStore.shared
        let state = store.state(tab)
        let names = state.selectedNames
        if names.count > 1, names.contains(name) {
            do {
                store.bulkDraft = try model.engine.formBulkDraft(document: tab.id, names: names)
                store.bulkError = nil
                store.propertiesDraft = nil
                model.activeDialog = "form.bulk_properties"
            } catch {
                model.toast(error.localizedDescription)
            }
            return
        }
        store.bulkDraft = nil
        do {
            let draft = try model.engine.formFieldDraft(document: tab.id, name: name, widget: UInt32(widget))
            store.propertiesOriginal = draft
            store.propertiesDraft = draft
            store.propertiesTab = start
            model.activeDialog = "form.field.properties"
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    /// Delete the selected widgets as one step and clear the selection.
    static func deleteSelected(_ model: AppModel, _ tab: DocumentTab) {
        let state = FormsStore.shared.state(tab)
        let keys = state.selection.map(\.record)
        guard !keys.isEmpty else { return }
        state.clearSelection()
        edit(model, tab) { try model.engine.formDeleteWidgets(document: tab.id, widgets: keys) }
    }

    /// The selection on the current page (⌘A while preparing).
    static func selectAll(_ tab: DocumentTab) {
        let state = FormsStore.shared.state(tab)
        var keys: [WidgetKey] = []
        for f in state.fields {
            for w in f.widgets where w.page.map(Int.init) == tab.currentPage { keys.append(WidgetKey(name: f.name, widget: Int(w.index))) }
        }
        state.selected = keys.first
        state.also = Array(keys.dropFirst())
    }

    /// Flash a field on the page (Fields panel and Calculation order clicks).
    static func flash(_ tab: DocumentTab, page: Int, rect: FormViewRect) {
        let state = FormsStore.shared.state(tab)
        tab.go(to: page)
        state.flash = (page, rect, Date())
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if let f = state.flash, Date().timeIntervalSince(f.at) >= 1.1 { state.flash = nil }
        }
    }

    /// Tab / Shift+Tab: commit and move to the next fillable widget in the document's tab order.
    static func tabToNext(_ model: AppModel, _ tab: DocumentTab, forward: Bool) {
        let state = FormsStore.shared.state(tab)
        guard let focus = state.focus else { return }
        guard commitTyping(model, tab) else { return }
        state.refresh(tab, engine: model.engine)
        var order: [(tab: UInt64, field: FormFieldInfo, widget: Int)] = []
        for f in state.fields where f.fillable {
            for w in f.widgets where w.page != nil && !w.hidden { order.append((w.tab, f, Int(w.index))) }
        }
        order.sort { $0.tab < $1.tab }
        guard !order.isEmpty else { return }
        let pos = order.firstIndex { $0.field.name == focus.name && $0.widget == focus.widget } ?? order.firstIndex { $0.field.name == focus.name } ?? 0
        let next = order[forward ? (pos + 1) % order.count : (pos + order.count - 1) % order.count]
        state.focus = FieldFocus(name: next.field.name, widget: next.widget, text: next.field.draftText, selectAll: true)
        if let page = next.field.widgets[next.widget].page { tab.go(to: Int(page), recordHistory: false) }
    }

    /// The arrows step through a radio group and select the button (upstream `step_radio`).
    static func stepRadio(_ model: AppModel, _ tab: DocumentTab, forward: Bool) {
        let state = FormsStore.shared.state(tab)
        guard let focus = state.focus, let f = state.field(focus.name), f.kind == .radio else { return }
        let stops = f.widgets.filter { $0.page != nil && !$0.hidden }.map { Int($0.index) }
        guard let pos = stops.firstIndex(of: focus.widget) else { return }
        let target = stops[forward ? (pos + 1) % stops.count : (pos + stops.count - 1) % stops.count]
        state.focus = FieldFocus(name: f.name, widget: target, text: "")
        edit(model, tab) { try model.engine.formSelectRadio(document: tab.id, name: f.name, widget: UInt32(target)) }
    }

    /// Run a push button's action (upstream `canvas/area.rs::run_button`).
    static func pressButton(_ model: AppModel, _ tab: DocumentTab, name: String) {
        do {
            switch try model.engine.formPressButton(document: tab.id, name: name) {
            case .noAction:
                model.toast(String(localized: "\(name) has no action"))
            case .changed(let summary):
                tab.update(summary)
                model.refreshCommands()
                FormsStore.shared.state(tab).invalidate()
            case .layersChanged:
                tab.update(tab.summary)
            case .named(let action):
                switch action {
                case "Print": model.run("print.dialog")
                case "SaveAs": model.run("file.save_as")
                case "NextPage": tab.go(to: tab.currentPage + 1, recordHistory: false)
                case "PrevPage": tab.go(to: tab.currentPage - 1, recordHistory: false)
                case "FirstPage": tab.go(to: 0)
                case "LastPage": tab.go(to: tab.pageCount - 1)
                default: model.toast(String(localized: "\(name): the \(action) action isn’t supported yet"))
                }
            case .uri(let url):
                openLink(model, url)
            case .goTo(let page):
                tab.go(to: min(Int(page), tab.pageCount - 1))
            case .alert(let message):
                model.toast(message)
            case .submit(let url):
                model.toast(String(localized: "\(name) submits the form to \(url); Maestro PDF doesn’t send form data. Save the document to keep your entries."))
            case .importIcon:
                chooseFieldImage(model, tab, name: name)
            case .script(let script):
                runButtonScript(model, tab, name: name, script: script)
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    /// Run a push button's JavaScript with the button as its target (upstream `run_button_script`
    /// and `handle_js`): what it changed is in the document, its console output goes to the
    /// JavaScript console, its requests are carried out and its messages shown.
    static func runButtonScript(_ model: AppModel, _ tab: DocumentTab, name: String, script: String) {
        // A script reads the fields: include what's still being typed in one.
        guard commitTyping(model, tab) else { return }
        let run: FormScriptRun
        do {
            run = try model.engine.formRunButtonScript(document: tab.id, name: name, script: script)
        } catch {
            model.toast(String(localized: "\(name): \(error.localizedDescription)"))
            return
        }
        tab.update(run.summary)
        model.refreshCommands()
        FormsStore.shared.state(tab).invalidate()
        let store = FormsStore.shared
        if run.scriptsOff, !store.scriptsOffNoted.contains(tab.id) {
            store.scriptsOffNoted.insert(tab.id)
            model.toast(String(localized: "This form’s scripts are turned off because one ran too long. Reopen the document to run them again."))
        }
        ReviewToolsStore.shared.consoleLog += run.console
        for request in run.requests {
            switch request {
            case .print: model.run("print.dialog")
            case .goToPage(let page): tab.go(to: min(Int(page), max(tab.pageCount - 1, 0)))
            case .launchUrl(let url): openLink(model, url)
            case .submit(let url):
                model.toast(String(localized: "The form asks to be submitted to \(url); Maestro PDF doesn’t send form data. Save the document to keep your entries."))
            case .saveAs: model.run("file.save_as")
            case .showPanel(let panel):
                // Show/Hide: a panel already showing closes.
                if let panel = RightPanel(rawValue: panel) { model.toggleRightPanel(panel) }
            }
        }
        for message in run.alerts { model.toast(scriptMessage: message) }
    }

    /// A click on a signature field: a signed one opens in the Signatures panel, an empty one is
    /// signed (upstream `canvas.rs`, `sign.field`).
    static func openSignatureField(_ model: AppModel, _ tab: DocumentTab, name: String) {
        if (try? model.engine.formSignatureSigned(document: tab.id, name: name)) == true {
            SigningState.shared.expandedSignatures.insert(name)
            if model.rightPanel != .signatures { model.toggleRightPanel(.signatures) }
        } else {
            SigningCommands.startSigning(model: model, page: tab.currentPage, rect: nil, field: name, certify: nil)
        }
    }

    static func openLink(_ model: AppModel, _ link: String) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else {
            model.toast(String(localized: "The link “\(link)” can’t be opened"))
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Open this link?")
        alert.informativeText = link
        alert.addButton(withTitle: String(localized: "Open"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
    }

    /// An image field: choose the picture it shows.
    static func chooseFieldImage(_ model: AppModel, _ tab: DocumentTab, name: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .bmp]
        panel.message = String(localized: "Choose an image for \(name)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        edit(model, tab) { try model.engine.formSetFieldImage(document: tab.id, name: name, path: url.path) }
    }
}
