import Foundation
import SwiftUI

// Export, optimize, protect, redact, OCR, standards.

extension CommandRouter {
    static func registerConvertProtectCommands(_ r: CommandRouter) {
        // Toasts sit above the progress card while a job shows it (upstream measures the card).
        ToastStack.extraBottomProvider = { CP.state.cardJob != nil ? 72 : 0 }
        registerExport(r)
        registerOptimize(r)
        registerProtect(r)
        registerRedact(r)
        registerOcr(r)

        r.on("standards.pdfa") { m in
            CP.state.pdfaIssues = nil
            m.activeDialog = CPDialog.pdfa
        }
        // "actions.optimize_scans" is handled by another area (merge decision).

        r.dialog(CPDialog.protect) { AnyView(ProtectSheet()) }
        r.dialog(CPDialog.unlock) { AnyView(UnlockSheet()) }
        r.dialog(CPDialog.security) { AnyView(SecurityPropertiesSheet()) }
        r.dialog(CPDialog.export) { AnyView(ExportSheet()) }
        r.dialog(CPDialog.optimize) { AnyView(OptimizeSheet()) }
        r.dialog(CPDialog.reduce) { AnyView(ReduceSheet()) }
        r.dialog(CPDialog.reduceResult) { AnyView(ReduceResultSheet()) }
        r.dialog(CPDialog.audit) { AnyView(SpaceAuditSheet()) }
        r.dialog(CPDialog.redactPages) { AnyView(RedactPagesSheet()) }
        r.dialog(CPDialog.redactSearch) { AnyView(RedactSearchSheet()) }
        r.dialog(CPDialog.redactProps) { AnyView(RedactPropertiesSheet()) }
        r.dialog(CPDialog.redactApply) { AnyView(RedactApplySheet()) }
        r.dialog(CPDialog.removeHidden) { AnyView(RemoveHiddenSheet()) }
        r.dialog(CPDialog.sanitize) { AnyView(SanitizeSheet()) }
        r.dialog(CPDialog.recognize) { AnyView(RecognizeTextSheet()) }
        r.dialog(CPDialog.enhanceScan) { AnyView(EnhanceScanSheet()) }
        r.dialog(CPDialog.pdfa) { AnyView(PdfaSheet()) }
        r.dialog(CPDialog.wizard) { AnyView(ScanActionWizardSheet()) }

        // A closed document's review goes with it.
        r.onTabClose { id in
            ocrReviewsForgetDocument(document: id)
            if CP.state.review?.document == id { CP.state.review = nil }
        }

        r.toolPanel("redact") { AnyView(RedactToolPanel()) }
        r.pageOverlay("redact-hover") { ctx in AnyView(RedactHoverOverlay(context: ctx)) }
        r.pageOverlay("redact") { ctx in AnyView(RedactOverlay(context: ctx)) }
        r.pageOverlay("camera") { ctx in AnyView(CameraOverlay(context: ctx)) }
        // The camera tool's bar floats at the document area's top right (upstream `camera_ui::bar`).
        r.documentOverlay("camera-bar") { tab in AnyView(CameraBarOverlay(tab: tab)) }

        // A running optimization, scan clean-up, recognition or export shows the upstream app's progress
        // card at the bottom centre of the document area (`widgets::progress_notice`).
        r.documentOverlay("convert-progress") { _ in AnyView(JobProgressOverlay()) }
        // The secured-document notice (upstream notice 5), above forms (65).
        NoticeRegistry.add("secured", priority: 50) { model, tab in
            guard CP.state.showSecuredNotice, !tab.noticeDismissed else { return nil }
            _ = tab.summary
            guard let info = try? model.engine.securityInfo(document: tab.id), info.restricted else { return nil }
            return AnyView(SecuredNotice(tab: tab, info: info))
        }
    }

    private static func registerExport(_ r: CommandRouter) {
        let office: [(String, OfficeKind)] = [("export.docx", .docx), ("export.pptx", .pptx), ("export.html", .html), ("export.rtf", .rtf)]
        for (id, kind) in office {
            r.on(id) { m in OfficeExport.run(kind, model: m) }
        }
        let kinds: [(String, ExportKind)] = [("export.image", .image), ("export.text", .text), ("export.all_images", .allImages)]
        for (id, kind) in kinds {
            r.on(id) { m in
                guard m.activeTab != nil else { return }
                CP.state.exportKind = kind
                m.activeDialog = CPDialog.export
            }
        }
    }

    private static func registerOptimize(_ r: CommandRouter) {
        r.on("optimize.reduce") { m in m.activeDialog = CPDialog.reduce }
        r.on("optimize.advanced") { m in m.activeDialog = CPDialog.optimize }
    }

    private static func registerProtect(_ r: CommandRouter) {
        let canUnlock: @MainActor (AppModel) -> Bool = { m in
            guard let tab = m.activeTab else { return false }
            return (try? m.engine.securityInfo(document: tab.id))?.canUnlock ?? false
        }
        // "protect.properties" is handled by another area (merge decision).
        r.on("protect.unlock") { m in
            CP.state.unlockThen = nil
            m.activeDialog = CPDialog.unlock
        }
        r.on("protect.password") { m in
            // A restricted document's security changes once its permissions password is entered.
            if canUnlock(m) {
                CP.state.unlockThen = "protect.password"
                m.activeDialog = CPDialog.unlock
                return
            }
            CP.state.protect = protectDefaults()
            m.activeDialog = CPDialog.protect
        }
        r.on("protect.remove") { m in
            if canUnlock(m) {
                CP.state.unlockThen = "protect.remove"
                m.activeDialog = CPDialog.unlock
                return
            }
            CP.edit(m, toast: String(localized: "Security will be removed when you save")) { engine, id in try engine.removeProtection(document: id) }
        }
        r.on("protect.remove_hidden") { m in
            guard let tab = m.activeTab else { return }
            let found = (try? m.engine.hiddenInfo(document: tab.id)) ?? []
            CP.state.hidden = found.map { HiddenRow(id: $0.id, label: $0.label, count: $0.count, on: $0.count > 0) }
            m.activeDialog = CPDialog.removeHidden
        }
    }

    private static func registerRedact(_ r: CommandRouter) {
        r.on("redact.mark") { m in
            m.quickTool = .redact
            m.leftPanel = .tool("redact")
            m.leftOpen = true
            // A text selection made first is marked right away (upstream `redact.mark`).
            if let tab = m.activeTab, let s = ReadingStore.state(for: tab).selection, !s.quads.isEmpty {
                let look = CP.state.redactPrefs.look
                // upstream clears the selection once it is marked.
                ReadingActions.clearSelection(tab)
                CP.edit(m) { engine, id in try engine.redactMarkQuads(document: id, page: UInt32(s.page), quads: s.quads, look: look) }
            }
        }
        r.on("redact.pages") { m in
            if let tab = m.activeTab {
                CP.state.redactPages = RedactPagesDraft(current: true, from: tab.currentPage + 1, to: tab.pageCount)
            }
            m.activeDialog = CPDialog.redactPages
        }
        r.on("redact.search") { m in
            CP.state.redactFound = nil
            m.activeDialog = CPDialog.redactSearch
        }
        r.on("redact.properties") { m in
            CP.state.redactBefore = CP.state.redactPrefs
            m.activeDialog = CPDialog.redactProps
        }
        r.on("redact.apply") { m in
            let marks = m.activeTab.flatMap { try? m.engine.redactionMarkCount(document: $0.id) } ?? 0
            if marks == 0 {
                m.toast(String(localized: "There are no redaction marks to apply"))
            } else {
                m.activeDialog = CPDialog.redactApply
            }
        }
        r.on("redact.clear") { m in CP.edit(m) { engine, id in try engine.clearRedactions(document: id) } }
        r.on("redact.sanitize") { m in m.activeDialog = CPDialog.sanitize }
    }

    private static func registerOcr(_ r: CommandRouter) {
        r.on("ocr.recognize") { m in m.activeDialog = CPDialog.recognize }
        r.on("ocr.recognize_batch") { m in OCR.batch(model: m) }
        r.on("ocr.enhance") { m in m.activeDialog = CPDialog.enhanceScan }
        r.on("ocr.enhance_camera") { m in CameraTool.begin(model: m) }
        // Correct recognized text replaces the canvas while open (upstream `ocr_verify.open`).
        r.on("ocr.correct") { m in OcrVerify.open(m) }
        r.workspace(OcrVerify.key) { AnyView(OcrReviewWorkspace()) }
    }
}
