#if DEBUG
import AppKit
import SwiftUI

/// DEBUG automation: `--dialog-snapshots <dir>` (optionally `--dialog-snapshots-pdf <path>`) opens
/// the showcase PDF and renders every dialog and sheet to `<dir>/<Name>-light.png` and
/// `-dark.png` at 2x, at the dialog's own size, through an offscreen NSHostingView. Each dialog is
/// set up the way the app opens it (its real opener or store), on the showcase document.
@MainActor
enum DialogSnapshots {
    /// The showcase in the repository (this file is `MaestroPDF/App/DialogSnapshots.swift`).
    static var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/showcase.pdf")
    }

    /// A dialog that can't be set up outside its flow.
    struct Skip: Error { let reason: String }

    /// One PNG pair: its name, the state it needs, and the view (`nil` = the router's dialog).
    struct Shot {
        let name: String
        var key: String?
        var setup: @MainActor (Context) async throws -> Void = { _ in }
        var view: ((Context) -> AnyView)?
    }

    /// What the setups share: the model, the showcase tab and whatever they made for later shots.
    final class Context {
        let model: AppModel
        let tab: DocumentTab
        let pdf: URL
        let scratch: URL
        var digitalID: DigitalIdEntry?
        var certChain: [CertificateInfo] = []
        init(model: AppModel, tab: DocumentTab, pdf: URL, scratch: URL) {
            self.model = model
            self.tab = tab
            self.pdf = pdf
            self.scratch = scratch
        }
        var engine: Engine { model.engine }
    }

    /// Write the snapshots; prints one line per file and a final count.
    static func write(to directory: URL, pdf: URL?, model: AppModel) async {
        let pdf = pdf ?? fixture
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("maestro-dialog-snapshots-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            print("dialog snapshots: can't create folders: \(error.localizedDescription)")
            return
        }
        // The showcase as its own tab (not through `open(url:)`, so Recents stay as they were).
        let tab: DocumentTab
        do {
            let summary = try model.engine.openFile(path: pdf.path, password: nil)
            tab = DocumentTab(summary: summary, url: pdf, engine: model.engine)
        } catch {
            print("dialog snapshots: can't open \(pdf.path): \(error.localizedDescription)")
            return
        }
        model.activeDialog = nil  // a Recovery sheet from launch
        model.tabs.append(tab)
        model.activate(tab.id)
        let context = Context(model: model, tab: tab, pdf: pdf, scratch: scratch)

        let savedLeftovers = DialogsServices.shared.leftovers
        let savedIDs = SigningState.shared.digitalIDs
        var written = 0
        var rendered = 0
        var skipped: [(String, String)] = []
        let shots = shots()
        let covered = Set(shots.compactMap(\.key))
        // Any dialog registered later and not listed here still gets a plain render, under its key.
        let extra = model.router.dialogs.keys.filter { !covered.contains($0) }.sorted().map { Shot(name: "Unlisted-\($0)", key: $0) }

        for shot in shots + extra {
            var files: [URL] = []
            for dark in [false, true] {
                // Each render starts from the state its opener sets (a view may change the stores).
                if model.activeTabID != tab.id { model.activate(tab.id) }
                let view: AnyView
                do {
                    try await shot.setup(context)
                    model.activeDialog = nil  // the opener's own sheet in the main window stays shut
                    if let make = shot.view {
                        view = make(context)
                    } else if let key = shot.key, let make = model.router.dialogs[key] {
                        view = make()
                    } else {
                        throw Skip(reason: "no dialog is registered for \(shot.key ?? "?")")
                    }
                } catch {
                    model.activeDialog = nil
                    skipped.append((shot.name, (error as? Skip)?.reason ?? error.localizedDescription))
                    files = []
                    break
                }
                let url = directory.appendingPathComponent("\(shot.name)-\(dark ? "dark" : "light").png")
                if await render(view, model: model, dark: dark, to: url) {
                    files.append(url)
                    print(url.path)
                }
            }
            if !files.isEmpty { rendered += 1 }
            written += files.count
        }

        // Put back what the setups changed outside the showcase.
        model.activeDialog = nil
        LinkPrompt.pending = nil
        RemoteLinkPrompt.pending = nil
        DialogsServices.shared.leftovers = savedLeftovers
        SigningState.shared.digitalIDs = savedIDs
        SigningState.shared.signDraft = nil
        SigningState.shared.certChain = []
        if let copy = ReduceState.shared.result?.tempURL { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        ReduceState.shared.result = nil
        model.home.combine.clear()
        model.close(tab.id)
        try? FileManager.default.removeItem(at: scratch)

        for (name, reason) in skipped { print("skipped \(name): \(reason)") }
        print("dialog snapshots: \(written) files, \(rendered) dialogs, \(skipped.count) skipped, in \(directory.path)")
        fflush(stdout)
    }

    /// Render `view` in an offscreen window with the sheet's environment; `false` when it has no size.
    private static func render(_ view: AnyView, model: AppModel, dark: Bool, to url: URL) async -> Bool {
        let host = NSHostingView(rootView: AnyView(view.environment(model).background(Color(nsColor: .windowBackgroundColor))))
        // Off the screen but key, as a sheet is: default buttons and focus draw as they do in use.
        let window = KeyWindow(contentRect: CGRect(x: -30000, y: -30000, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        func fit() -> CGSize {
            let s = host.fittingSize
            let size = CGSize(width: max(1, min(s.width.rounded(.up), 2400)), height: max(1, min(s.height.rounded(.up), 2400)))
            window.setContentSize(size)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            return size
        }
        _ = fit()
        // `.task` and `.onAppear` loads (properties, previews, counts) finish before the picture.
        try? await Task.sleep(for: .milliseconds(700))
        let size = fit()
        try? await Task.sleep(for: .milliseconds(100))
        guard size.width > 20, size.height > 20,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = size  // 2 pixels per point
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    /// A borderless window that can be key.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    // MARK: - The dialogs

    // swiftlint:disable:next function_body_length
    private static func shots() -> [Shot] {
        var list: [Shot] = []
        func dialog(_ name: String, _ key: String, setup: @escaping @MainActor (Context) async throws -> Void = { _ in }) {
            list.append(Shot(name: name, key: key, setup: setup))
        }
        func command(_ name: String, _ key: String, _ id: String) {
            dialog(name, key) { c in _ = c.model.router.run(id, in: c.model) }
        }

        // Shell: a protected document's password, first ask and after a wrong one.
        list.append(Shot(name: "PasswordSheet", view: { c in AnyView(PasswordSheet(prompt: AppModel.PasswordPrompt(url: c.pdf))) }))
        list.append(Shot(name: "PasswordSheet-wrong", view: { c in AnyView(PasswordSheet(prompt: AppModel.PasswordPrompt(url: c.pdf, wrong: true))) }))

        // Home and Combine.
        dialog("PinToolsSheet", HomeDialogs.pinTools)
        dialog("CreateImagesSheet", HomeDialogs.createImages) { c in
            // Create ▸ Images after picking one image (the app icon, as PNG).
            guard let tiff = NSApp.applicationIconImage?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                throw Skip(reason: "no app icon to use as the picked image")
            }
            c.model.home.imageImport = [NamedFile(name: "Maestro PDF.png", bytes: png)]
        }
        let combineRow: (Context) throws -> UInt64 = { c in
            let store = c.model.home.combine
            store.bind(c.model)
            if store.rows.isEmpty {
                _ = try store.list.addPaths(engine: c.engine, paths: [c.pdf.path])
                store.refresh()
            }
            guard let row = store.rows.first else { throw Skip(reason: "Combine didn't take the showcase") }
            return row.id
        }
        list.append(Shot(name: "CombinePreviewSheet", setup: { c in c.model.home.combine.preview = (try combineRow(c), 0) },
                         view: { _ in AnyView(CombinePreviewSheet()) }))
        list.append(Shot(name: "CombineUnlockSheet", setup: { c in _ = try combineRow(c) },
                         view: { c in AnyView(CombineUnlockSheet(ids: c.model.home.combine.rows.prefix(1).map(\.id))) }))

        // Comments.
        command("SummarizeCommentsSheet", "comment.summarize", "comment.summarize")

        // Fill & Sign: the signature pad in each mode, and initials.
        for mode in SignatureDraft.Mode.allCases {
            dialog("SignaturePadSheet-\(mode.rawValue)", SigningCommands.padDialog) { c in
                SigningCommands.openPad(initials: false, model: c.model)
                SigningState.shared.signatureDraft.mode = mode
            }
        }
        dialog("SignaturePadSheet-initials", SigningCommands.padDialog) { c in SigningCommands.openPad(initials: true, model: c.model) }

        // Sign with a digital ID: a new ID made with the dialog's own Create step, in a temporary
        // folder (the Keychain is left alone), then each step.
        let makeID: (Context) throws -> DigitalIdEntry = { c in
            if let id = c.digitalID { return id }
            var n = NewIDDraft()
            n.name = "Ada Lovelace"
            n.organization = "Macloving"
            n.email = "ada@example.com"
            n.country = "GB"
            n.password = "snapshot"
            n.confirm = "snapshot"
            let id = try SigningEngine.makeID(n, folder: c.scratch.path)
            c.digitalID = id
            return id
        }
        for step in [SignStep.configure, .choose, .signAs] {
            dialog("SignDialog-\(step)", SigningCommands.signDialog) { c in
                let state = SigningState.shared
                state.digitalIDs = step == .configure ? [] : [try makeID(c)]
                var d = SignDraft(tab: c.tab.id, page: 0, rect: [72, 72, 272, 132], field: nil, certify: nil, step: step)
                d.selected = step == .configure ? nil : 0
                d.graphic = .name
                state.signDraft = d
            }
        }
        // The certificate viewer on a real chain: a copy of the showcase signed with that ID.
        dialog("CertificateViewerSheet", SigningCommands.certificateDialog) { c in
            if c.certChain.isEmpty {
                let id = try makeID(c)
                let copy = try c.engine.openFile(path: c.pdf.path, password: nil)
                defer { try? c.engine.close(document: copy.id) }
                var d = SignDraft(tab: copy.id, page: 0, rect: nil, field: nil, certify: nil, step: .signAs)
                d.password = "snapshot"
                let out = c.scratch.appendingPathComponent("showcase_signed.pdf")
                _ = try c.engine.signDocument(document: copy.id, request: SigningCommands.request(from: d, entry: id, graphic: nil), outPath: out.path)
                let signed = try c.engine.openFile(path: out.path, password: nil)
                defer { try? c.engine.close(document: signed.id) }
                guard let record = try c.engine.signatureList(document: signed.id).first(where: { $0.certificate != nil }), let cert = record.certificate else {
                    throw Skip(reason: "the signed copy has no certificate")
                }
                c.certChain = record.chain.isEmpty ? [cert] : record.chain
            }
            SigningState.shared.certChain = c.certChain
        }

        // Forms: Field Properties on each tab of the showcase's first text field, then Shared Field
        // Properties for two fields and Duplicate.
        let fields: (Context) -> [FieldRef] = { c in
            FormsStore.shared.fresh(c.tab, engine: c.engine).fields.map { FieldRef(name: $0.name, kind: $0.kind) }
        }
        let firstText: (Context) throws -> FieldRef = { c in
            guard let f = fields(c).first(where: { $0.kind == .text }) ?? fields(c).first else { throw Skip(reason: "the document has no form fields") }
            return f
        }
        for t in FieldPropertiesTab.tabs(for: .text) {
            dialog("FieldPropertiesSheet-\(t.rawValue)", "form.field.properties") { c in
                let f = try firstText(c)
                guard FieldPropertiesTab.tabs(for: f.kind).contains(t) else { throw Skip(reason: "the first field has no \(t.rawValue) tab") }
                FormActions.openProperties(c.model, c.tab, name: f.name, widget: 0, tab: t)
            }
        }
        dialog("SharedFieldPropertiesSheet", "form.bulk_properties") { c in
            let names = fields(c).filter { $0.kind == .text }.prefix(2).map(\.name)
            guard names.count == 2 else { throw Skip(reason: "the document has fewer than two text fields") }
            let store = FormsStore.shared
            store.bulkDraft = try c.engine.formBulkDraft(document: c.tab.id, names: Array(names))
            store.bulkError = nil
            store.propertiesDraft = nil
        }
        dialog("DuplicateFieldSheet", "form.duplicate") { c in FormsStore.shared.duplicateName = try firstText(c).name }

        // Review tools.
        dialog("CreateStampSheet", "review.create_stamp") { c in
            StampActions.start(c.model, file: c.pdf.lastPathComponent, data: try Data(contentsOf: c.pdf))
        }
        command("CompareFilesSheet", "review.compare", "doc.compare")
        dialog("A11yOptionsSheet", "review.a11y_options")
        dialog("AltTextSheet", "review.alt_text") { c in A11yActions.startAltText(c.model) }
        command("ActionWizardSheet", "review.action_wizard", "actions.wizard")
        command("JavaScriptConsoleSheet", "review.js_console", "tools.js_console")
        command("DocumentJavaScriptsSheet", "review.document_js", "tools.document_js")

        // Organize pages.
        dialog("RotatePagesSheet", OrganizeDialog.rotate) { c in Organize.openRotate(c.model) }
        dialog("ExtractPagesSheet", OrganizeDialog.extract) { c in Organize.openExtract(c.model) }
        dialog("SplitDocumentSheet", OrganizeDialog.split) { c in Organize.openSplit(c.model) }
        dialog("ReplacePagesSheet", OrganizeDialog.replace) { c in
            // Replace Pages after choosing the showcase itself as the source file.
            let count = try c.engine.pageCountOfFile(document: c.tab.id, path: c.pdf.path)
            let page = c.tab.currentPage
            OrganizeStore.shared.replace = ReplaceDraft(
                document: c.tab.id, generation: (try? c.engine.editGeneration(document: c.tab.id)) ?? 0, path: c.pdf.path,
                name: c.pdf.lastPathComponent, sourcePages: Int(count), from: page + 1, to: page + 1, pages: [page])
        }
        dialog("NumberPagesSheet", OrganizeDialog.number) { c in Organize.openNumber(c.model) }
        dialog("PagePropertiesSheet", OrganizeDialog.pageProperties) { c in Organize.openPageProperties(c.model) }
        dialog("PageBoxesSheet", OrganizeDialog.boxes) { c in Organize.openBoxes(c.model) }

        // Navigation.
        dialog("NavWordCountSheet", NavWordCountSheet.key)
        dialog("TextStyleBookmarksSheet", TextStyleBookmarksSheet.key) { c in BookmarkActions.fromTextStyles(model: c.model, tab: c.tab) }
        dialog("LinkPromptSheet", LinkPrompt.key) { c in ReadingActions.requestURL("https://macloving.app/support", model: c.model) }
        dialog("RemoteLinkPromptSheet", RemoteLinkPrompt.key) { c in
            RemoteLinkPrompt.pending = (c.tab.id, c.pdf.path, ReadingActions.RemoteLink(file: c.pdf.lastPathComponent, page: 0, userTop: nil, named: nil))
        }

        // Document properties (each tab), print, word count, shortcuts, recovery.
        for t in PropertiesTab.allCases {
            dialog("PropertiesSheet-\(t.rawValue)", "properties") { c in c.model.openProperties(t) }
        }
        command("PrintSheet", "print", "print.dialog")
        command("WordCountSheet", "word-count", "file.word_count")
        command("ShortcutsSheet", "shortcuts", "help.shortcuts")
        dialog("RecoverySheet", "recovery") { c in
            // What a crash leaves behind: an autosave of the showcase from a few minutes ago.
            let meta = RecoveryStore.Meta(key: "snapshot", name: c.pdf.lastPathComponent, path: c.pdf.path,
                                          savedAt: Date().addingTimeInterval(-300), encrypted: false, instance: 1)
            DialogsServices.shared.leftovers = [RecoveryStore.Entry(meta: meta)]
        }
        dialog("RecoveryPasswordSheet", "recovery-password") { _ in
            throw Skip(reason: "needs an encrypted crash-recovery file in DialogsServices' private password queue; setting one up means writing into the real Recovery folder")
        }

        // Convert & protect.
        command("ProtectSheet", CPDialog.protect, "protect.password")
        command("UnlockSheet", CPDialog.unlock, "protect.unlock")
        dialog("SecurityPropertiesSheet", CPDialog.security)
        for (suffix, id) in [("image", "export.image"), ("text", "export.text"), ("allImages", "export.all_images")] {
            command("ExportSheet-\(suffix)", CPDialog.export, id)
        }
        command("OptimizeSheet", CPDialog.optimize, "optimize.advanced")
        dialog("SpaceAuditSheet", CPDialog.audit)
        command("ReduceSheet", CPDialog.reduce, "optimize.reduce")
        list.append(Shot(name: "ReduceResultSheet", key: CPDialog.reduceResult, setup: { c in
            // A real Reduce File Size run on the showcase; its copy waits in the review sheet.
            guard ReduceState.shared.result == nil else { return }
            ReduceState.shared.goal = .best
            Optimize.reduce(model: c.model)
            let deadline = Date().addingTimeInterval(60)
            while ReduceState.shared.result == nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
                if c.model.activeDialog != nil { c.model.activeDialog = nil }
            }
            guard ReduceState.shared.result != nil else { throw Skip(reason: "Reduce File Size didn't finish in 60 s") }
        }))
        command("RedactPagesSheet", CPDialog.redactPages, "redact.pages")
        command("RedactSearchSheet", CPDialog.redactSearch, "redact.search")
        command("RedactPropertiesSheet", CPDialog.redactProps, "redact.properties")
        dialog("RedactApplySheet", CPDialog.redactApply)
        command("RemoveHiddenSheet", CPDialog.removeHidden, "protect.remove_hidden")
        command("SanitizeSheet", CPDialog.sanitize, "redact.sanitize")
        command("RecognizeTextSheet", CPDialog.recognize, "ocr.recognize")
        command("EnhanceScanSheet", CPDialog.enhanceScan, "ocr.enhance")
        command("PdfaSheet", CPDialog.pdfa, "standards.pdfa")
        dialog("ScanActionWizardSheet", CPDialog.wizard)

        // Edit content: header & footer, watermark, background, Bates numbering, link properties.
        let marks: [(String, PageMarkKind)] = [("header", .headerFooter), ("watermark", .watermark), ("background", .background)]
        for (suffix, kind) in marks {
            dialog("MarksSheet-\(suffix)", EditContent.marksDialog) { c in EditContent.openMarks(c.model, kind: kind, replace: false) }
        }
        command("MarksSheet-bates", EditContent.marksDialog, "edit.bates")
        dialog("LinkPropertiesSheet", EditContent.linkDialog) { c in
            // A new link area drawn on the first page.
            EditContent.openLinkProperties(c.model, key: EditPageKey(document: c.tab.id, page: 0),
                                           rect: EditRect(x0: 72, y0: 72, x1: 272, y1: 100), existing: nil)
        }
        return list
    }

    /// The two things the form setups need from a field.
    struct FieldRef {
        let name: String
        let kind: FormFieldType
    }
}
#endif
