import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Fill & Sign, digital signatures, Signatures panel.

extension CommandRouter {
    static func registerSigningCommands(_ r: CommandRouter) {
        // Fill & Sign tools.
        for tool in FillTool.allCases {
            r.on(tool.command) { model in SigningCommands.chooseFillTool(tool, model: model) }
        }
        r.on("sign.fill.signature.remove") { _ in SigningState.shared.signature = nil }
        r.on("sign.fill.initials.remove") { _ in SigningState.shared.initials = nil }
        r.on("sign.fill.signature.change") { model in SigningCommands.openPad(initials: false, model: model) }
        r.on("sign.fill.initials.change") { model in SigningCommands.openPad(initials: true, model: model) }

        // Use a certificate.
        r.on("sign.digital") { model in SigningCommands.chooseSignArea(certify: false, model: model) }
        r.on("sign.certify") { model in SigningCommands.chooseSignArea(certify: true, model: model) }
        r.on("sign.certify_invisible") { model in
            SigningCommands.startSigning(model: model, page: model.activeTab?.currentPage ?? 0, rect: nil, field: nil, certify: 2)
        }
        r.on("sign.validate") { model in SigningCommands.validate(model: model) }
        r.on("sign.panel") { model in
            model.rightPanel = .signatures
            model.lastRightPanel = .signatures
        }

        r.toolPanel("fill_sign") { AnyView(FillSignPanel()) }
        r.rightPanel(.signatures) { AnyView(SignaturesPanel()) }
        r.dialog(SigningCommands.padDialog) { AnyView(SignaturePadSheet()) }
        r.dialog(SigningCommands.signDialog) { AnyView(SignDialog()) }
        r.dialog(SigningCommands.certificateDialog) { AnyView(CertificateViewerSheet()) }
        r.pageOverlay("signature_badges") { ctx in AnyView(SignatureBadges(context: ctx)) }
        r.pageOverlay("fill_sign") { ctx in AnyView(FillSignOverlay(context: ctx)) }
        HotbarRegistry.add("fill_sign") { model in SigningHotbar.items(model) }
        NoticeRegistry.add("signed_version", priority: 20) { model, tab in SigningCommands.snapshotNotice(model: model, tab: tab) }
        NoticeRegistry.add("signatures", priority: 30) { model, tab in SigningCommands.notice(model: model, tab: tab) }
        r.onTabClose { id in SigningState.shared.forget(id) }
        r.onHistoryStep { tab in SigningState.shared.historyStepped(tab) }
    }
}

@MainActor
enum SigningCommands {
    static let padDialog = "sign.signature_pad"
    static let signDialog = "sign.digital_id"
    static let certificateDialog = "sign.certificate_viewer"

    // MARK: Fill & Sign

    /// A Fill & Sign tool command: pick the tool; Signature or Initials with nothing saved opens
    /// the pad first.
    static func chooseFillTool(_ tool: FillTool, model: AppModel) {
        FillTypeBoxEditor.commit(model: model)
        let state = SigningState.shared
        state.lastTool = tool
        model.quickTool = .fill(tool.rawValue)
        if (tool == .signature && state.signature == nil) || (tool == .initials && state.initials == nil) {
            openPad(initials: tool == .initials, model: model)
        }
    }

    /// Select what was just placed on `page` (the newest comment there), as upstream does after
    /// placing a signature or initials, so it can be moved or resized straight away.
    static func selectNewest(on page: Int, in tab: DocumentTab, model: AppModel) {
        guard let index = (try? model.engine.fillNewestAnnotation(document: tab.id, page: UInt32(page))) ?? nil else { return }
        let comments = CommentsStore.shared.state(tab)
        comments.selectOnly(CommentKey(page: UInt32(page), index: index))
        comments.reveal = true
    }

    /// Create or change the signature or initials.
    static func openPad(initials: Bool, model: AppModel) {
        let state = SigningState.shared
        if let saved = state.saved(initials: initials) {
            state.signatureDraft = SignatureDraft(initials: initials, saved: saved)
        } else {
            state.signatureDraft = SignatureDraft(initials: initials, name: state.author)
        }
        model.activeDialog = padDialog
    }

    // MARK: Digital signatures

    static func chooseSignArea(certify: Bool, model: AppModel) {
        model.quickTool = .signArea(certify: certify)
        model.toast(String(localized: "Drag to draw the area where the signature should appear."))
    }

    /// The rectangle (or field) is known: list the Keychain's IDs and show Sign with a Digital ID.
    static func startSigning(model: AppModel, page: Int, rect: [Double]?, field: String?, certify: UInt8?) {
        guard let tab = model.activeTab else { return }
        let state = SigningState.shared
        if let error = state.refreshKeychain(engine: model.engine) { model.toast(error) }
        let ids = state.digitalIDs
        var draft = SignDraft(tab: tab.id, page: page, rect: rect, field: field, certify: certify, step: ids.isEmpty ? .configure : .choose)
        draft.selected = ids.firstIndex { $0.unusable == nil }
        draft.graphic = state.signGraphic == .fillSign && state.signature == nil ? .name : state.signGraphic
        draft.image = state.signGraphicImage
        if draft.graphic == .image, draft.image == nil { draft.graphic = .name }
        state.signDraft = draft
        model.quickTool = .select
        model.activeDialog = signDialog
    }

    /// The request the bridge signs with, from the dialog's draft.
    static func request(from d: SignDraft, entry: DigitalIdEntry?, graphic: SavedSignature?) -> SignRequest {
        var kind = "name"
        var strokes: [[Float]] = []
        var text = ""
        var image: Data?
        switch graphic {
        case .drawn: kind = "strokes"; strokes = graphic?.flatStrokes ?? []
        case .typed(let t): kind = "typed"; text = t
        case .image(let png, _, _): kind = "image"; image = png
        case nil: break
        }
        return SignRequest(
            idPath: entry?.path ?? "", password: d.password, page: UInt32(max(d.page, 0)), rect: d.rect, field: d.field, certify: d.certify,
            reason: d.reason, location: d.location, showName: d.showName, showDate: d.showDate, showReason: d.showReason,
            showLocation: d.showLocation, showDistinguishedName: d.showDistinguishedName, showLabels: d.showLabels,
            graphic: kind, graphicStrokes: strokes, graphicText: text, graphicImage: image)
    }

    /// Sign as …: choose where to save (default `{stem}_signed.pdf` next to the document), sign,
    /// save and show the Signatures panel. Returns whether the dialog should close.
    static func finishSigning(model: AppModel) -> Bool {
        let state = SigningState.shared
        guard var d = state.signDraft, let tab = model.tab(d.tab) else { return true }
        // What's typed in a form field is signed with the document (upstream #166). A refused
        // value keeps the dialog open; the error says why.
        guard FormActions.commitTyping(model, tab) else { return false }
        guard let i = d.selected, state.digitalIDs.indices.contains(i), state.digitalIDs[i].unusable == nil else {
            state.signDraft?.error = String(localized: "Choose a digital ID.")
            return false
        }
        let entry = state.digitalIDs[i]
        let graphic: SavedSignature? = switch d.graphic {
        case .name: nil
        case .fillSign: state.signature
        case .image: d.image.map { .image(png: $0.png, width: Int($0.width), height: Int($0.height)) }
        }
        let request = request(from: d, entry: entry, graphic: (d.rect != nil || d.field != nil) ? graphic : nil)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let stem = (tab.title as NSString).deletingPathExtension
        panel.nameFieldStringValue = "\(stem)_signed.pdf"
        if let folder = tab.url?.deletingLastPathComponent() { panel.directoryURL = folder }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        // Sign what was typed while the save panel was open, too.
        guard FormActions.commitTyping(model, tab) else { return false }
        do {
            let summary = try model.engine.signDocument(document: tab.id, request: request, outPath: url.path)
            tab.url = url
            tab.update(summary)
            model.refreshCommands()
            state.signGraphic = d.graphic
            if d.graphic == .image { state.signGraphicImage = d.image }
            model.rightPanel = .signatures
            model.lastRightPanel = .signatures
            model.toast(String(localized: "Signed and saved to \(url.path)"))
            state.signDraft = nil
            return true
        } catch {
            d.error = error.localizedDescription
            state.signDraft = d
            return false
        }
    }

    static func validate(model: AppModel) {
        let state = SigningState.shared
        state.restoreTrust(engine: model.engine)
        let ders = ((try? model.engine.signatureTrustedCertificates()) ?? []).map(\.der)
        do {
            try model.engine.signatureSetTrustedCertificates(ders: ders)
        } catch {
            model.errorMessage = error.localizedDescription
        }
        redrawAll(model)
        model.rightPanel = .signatures
        model.lastRightPanel = .signatures
    }

    /// Trust exactly this certificate, revalidate, and remember it.
    static func trust(_ c: CertificateInfo, model: AppModel) {
        let state = SigningState.shared
        state.restoreTrust(engine: model.engine)
        do {
            try model.engine.signatureTrustCertificate(der: c.der)
            state.persistTrust(engine: model.engine)
        } catch {
            model.errorMessage = error.localizedDescription
        }
        redrawAll(model)
    }

    /// Trust changes verdicts, and verdicts choose what the display copy draws.
    static func redrawAll(_ model: AppModel) {
        for tab in model.tabs {
            if let summary = try? model.engine.summary(document: tab.id) { tab.update(summary) }
        }
    }

    static func export(_ c: CertificateInfo, model: AppModel) {
        guard let pem = try? model.engine.signatureCertificatePem(der: c.der) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cer") ?? .data]
        let safe = c.displayName.map { "/\\:".contains($0) ? "_" : $0 }
        panel.nameFieldStringValue = "\(String(safe)).cer"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(pem.utf8).write(to: url, options: .atomic)
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    /// Open the signed version as its own tab; a repeat switches to the tab already showing it.
    static func viewSignedVersion(_ s: SignatureRecord, model: AppModel) {
        guard let tab = model.activeTab else { return }
        let state = SigningState.shared
        // The same signed bytes from the same document: the tab already showing them.
        let source = state.snapshots[tab.id]?.from ?? tab.title
        if let existing = model.tabs.first(where: { t in
            state.snapshots[t.id].map { $0.from == source && $0.signedLen == s.signedLen } ?? false
        }) {
            model.activate(existing.id)
            return
        }
        do {
            let summary = try model.engine.signatureOpenSignedVersion(document: tab.id, signedLen: s.signedLen)
            let new = DocumentTab(summary: summary, url: nil, engine: model.engine)
            state.snapshots[new.id] = SignedSnapshot(from: source, revision: s.revision, signedLen: s.signedLen)
            model.tabs.append(new)
            model.activate(new.id)
        } catch {
            model.toast(String(localized: "Couldn't open the signed version: \(error.localizedDescription)"))
        }
    }

    /// The notice over a signed-version tab (upstream `canvas/bars.rs`, ahead of the signature
    /// bar): what it is, so it is never mistaken for the live document, and Close.
    static func snapshotNotice(model: AppModel, tab: DocumentTab) -> AnyView? {
        guard let snap = SigningState.shared.snapshots[tab.id] else { return nil }
        return AnyView(
            NoticeBar(symbol: Symbols.name(for: "clock"), symbolColor: Palette.accent, message: snap.message) {
                PillButton(title: String(localized: "Close"), isPrimary: true) { model.requestClose(tab.id) }
            }
        )
    }

    // MARK: Notice bar

    static func notice(model: AppModel, tab: DocumentTab) -> AnyView? {
        _ = tab.summary
        if !SigningState.shared.trustRestored {
            // Restored once, after the view update: revalidating rebuilds the documents' rasters.
            Task { @MainActor in
                let state = SigningState.shared
                guard !state.trustRestored else { return }
                state.restoreTrust(engine: model.engine)
                redrawAll(model)
            }
        }
        guard let banner = (try? model.engine.signatureBanner(document: tab.id)) ?? nil else { return nil }
        let (symbol, color): (String, Color) = switch banner.kind {
        case .certified: (Symbols.name(for: "badge-check"), Palette.accent)
        case .invalid: (Symbols.name(for: "circle-x"), Palette.danger)
        case .valid: (Symbols.name(for: "circle-check"), Palette.success)
        case .problems: (Symbols.name(for: "triangle-alert"), Palette.warning)
        }
        return AnyView(
            NoticeBar(symbol: symbol, symbolColor: color, message: banner.message) {
                PillButton(title: String(localized: "Signature panel")) {
                    model.rightPanel = .signatures
                    model.lastRightPanel = .signatures
                }
            }
        )
    }
}
