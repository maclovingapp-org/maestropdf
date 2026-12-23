import AppKit
import SwiftUI
import Testing
@testable import MaestroPDF

/// Renders the Forms views in an offscreen window, light and dark, for a visual check. Runs only
/// when `FORMS_SNAPSHOTS` names an output folder (`TEST_RUNNER_FORMS_SNAPSHOTS=… xcodebuild test`).
@MainActor
struct FormsSnapshotTests {
    nonisolated static var folder: URL? { ProcessInfo.processInfo.environment["FORMS_SNAPSHOTS"].map { URL(fileURLWithPath: $0) } }

    @Test(.enabled(if: FormsSnapshotTests.folder != nil)) func snapshots() throws {
        guard let folder = Self.folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = AppModel()
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
        let summary = try model.engine.openFile(path: path, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: path), engine: model.engine)
        model.tabs = [tab]
        model.activeTabID = tab.id
        model.refreshCommands()
        // A calculated field so Calculation order has content.
        let a = try model.engine.formAddField(document: tab.id, page: 1, rect: FormViewRect(x: 60, y: 80, width: 0, height: 0), click: true, tool: .text, join: nil)
        let b = try model.engine.formAddField(document: tab.id, page: 1, rect: FormViewRect(x: 60, y: 120, width: 0, height: 0), click: true, tool: .text, join: nil)
        tab.update(b.summary)
        if let an = a.added?.name, let bn = b.added?.name {
            let o = try model.engine.formFieldDraft(document: tab.id, name: bn, widget: 0)
            var e = o
            e.calculate = .simple(op: .sum, fields: [an, "Missing"])
            tab.update(try model.engine.formApplyFieldDraft(document: tab.id, original: o, edited: e))
        }
        let state = FormsStore.shared.fresh(tab, engine: model.engine)
        let first = state.fields.first { $0.kind == .text }

        func shot(_ name: String, width: CGFloat, height: CGFloat, _ view: some View) {
            for dark in [false, true] {
                let host = NSHostingView(rootView: view.environment(model).frame(width: width, height: height).background(Palette.window))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = host.appearance
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = rep.representation(using: .png, properties: [:])
                try? data?.write(to: folder.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }

        shot("fields-panel", width: 330, height: 640, InspectorPanel { FieldsPanel() }.padding(10))
        model.leftPanel = .tool("form")
        model.leftOpen = true
        if let f = first { state.select(WidgetKey(name: f.name, widget: 0), extend: false) }
        shot("fields-panel-preparing", width: 330, height: 640, InspectorPanel { FieldsPanel() }.padding(10))
        shot("prepare-panel", width: 272, height: 720, PrepareFormPanel())
        model.leftPanel = .calculationOrder
        shot("calc-panel", width: 300, height: 720, CalculationOrderPanel())
        if let f = first {
            let store = FormsStore.shared
            for t in FieldPropertiesTab.tabs(for: .text) {
                let d = try model.engine.formFieldDraft(document: tab.id, name: f.name, widget: 0)
                store.propertiesOriginal = d
                store.propertiesDraft = d
                store.propertiesTab = t
                shot("props-\(t.rawValue)", width: 720, height: 620, FieldPropertiesSheet())
            }
            let names = state.fields.filter { $0.kind == .text }.prefix(2).map(\.name)
            store.bulkDraft = try model.engine.formBulkDraft(document: tab.id, names: Array(names))
            shot("bulk", width: 600, height: 560, SharedFieldPropertiesSheet())
            store.duplicateName = f.name
            shot("duplicate", width: 380, height: 220, DuplicateFieldSheet())
            if let page = f.widgets.first?.page {
                tab.fieldHighlights = true
                model.leftPanel = .allTools
                let size = tab.pageSize(Int(page))
                let ctx = PageContext(tab: tab, page: Int(page), pointSize: size, scale: 1)
                shot("page-fill", width: size.width, height: size.height, ZStack(alignment: .topLeading) { Color.white; FormPageLayer(context: ctx) })
                model.leftPanel = .tool("form")
                shot("page-prepare", width: size.width, height: size.height, ZStack(alignment: .topLeading) { Color.white; FormPageLayer(context: ctx) })
                let draft = try model.engine.formTableNew(document: tab.id, page: page, rect: FormViewRect(x: 60, y: 300, width: 0, height: 0), click: true)
                store.tableSetup = FieldTableSetup(document: tab.id, revision: tab.revision, draft: draft)
                shot("table-window", width: 440, height: 560, FieldTableView())
                store.tableSetup = nil
            }
        }
        let calcPage = 1
        model.leftPanel = .calculationOrder
        let size = tab.pageSize(calcPage)
        if let bn = b.added?.name { state.selected = WidgetKey(name: bn, widget: 0) }
        // In a scroll view, as on the canvas, so the trace pill pins to the viewport's top.
        shot("page-calc", width: size.width, height: size.height * 0.6, ScrollView {
            ZStack(alignment: .topLeading) { Color.white; FormPageLayer(context: PageContext(tab: tab, page: calcPage, pointSize: size, scale: 1)) }
                .frame(width: size.width, height: size.height)
        })
        // Values just filled in, before the page's raster is redrawn.
        model.leftPanel = .allTools
        state.clearSelection()
        for f in state.fields {
            switch f.kind {
            case .text: if let s = try? model.engine.formSetValue(document: tab.id, name: f.name, value: .text(text: "Filled in")) { tab.update(s) }
            case .checkBox: if let s = try? model.engine.formToggle(document: tab.id, name: f.name, widget: 0) { tab.update(s) }
            default: break
            }
        }
        if let page = first?.widgets.first?.page {
            let size = tab.pageSize(Int(page))
            _ = FormsStore.shared.fresh(tab, engine: model.engine)
            shot("page-unbaked", width: size.width, height: size.height, ZStack(alignment: .topLeading) { Color.white; FormPageLayer(context: PageContext(tab: tab, page: Int(page), pointSize: size, scale: 1)) })
        }
    }
}
