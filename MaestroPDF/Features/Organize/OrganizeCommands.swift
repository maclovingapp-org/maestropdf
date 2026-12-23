import Foundation
import SwiftUI

// Organize pages grid and page commands (upstream `run_page_command`, `organize_panel.rs`,
// `canvas/organize.rs`, the page dialogs and the Crop tool).

extension CommandRouter {
    static func registerOrganizeCommands(_ r: CommandRouter) {
        r.on("page.organize") { m in
            if m.leftPanel == .organize { Organize.close(m) } else { Organize.open(m) }
        }
        r.on("page.rotate") { Organize.rotate($0, degrees: 90) }
        r.on("page.rotate_ccw") { Organize.rotate($0, degrees: -90) }
        r.on("page.rotate_dialog") { Organize.openRotate($0) }
        r.on("page.delete") { Organize.delete($0) }
        r.on("page.insert_blank") { Organize.insertBlank($0) }
        r.on("page.insert") { Organize.insertFromFile($0) }
        r.on("page.replace") { Organize.replaceFromFile($0) }
        r.on("page.extract") { Organize.openExtract($0) }
        r.on("page.split") { Organize.openSplit($0) }
        r.on("page.duplicate") { Organize.duplicate($0) }
        r.on("page.reverse") { Organize.reverse($0) }
        r.on("page.crop") { Organize.startCrop($0) }
        r.on("page.boxes") { Organize.openBoxes($0) }
        r.on("page.number") { Organize.openNumber($0) }
        r.on("page.properties") { Organize.openPageProperties($0) }
        r.on("page.copy") { Organize.copy($0, cut: false) }
        r.on("page.cut") { Organize.copy($0, cut: true) }
        r.on("page.paste") { Organize.paste($0) }

        r.toolPanel("organize") { AnyView(OrganizePanel()) }
        r.workspace("organize") { AnyView(OrganizeWorkspace()) }
        r.pageOverlay("crop") { context in AnyView(CropOverlay(context: context)) }

        r.dialog(OrganizeDialog.rotate) { AnyView(RotatePagesSheet()) }
        r.dialog(OrganizeDialog.extract) { AnyView(ExtractPagesSheet()) }
        r.dialog(OrganizeDialog.split) { AnyView(SplitDocumentSheet()) }
        r.dialog(OrganizeDialog.replace) { AnyView(ReplacePagesSheet()) }
        r.dialog(OrganizeDialog.number) { AnyView(NumberPagesSheet()) }
        r.dialog(OrganizeDialog.pageProperties) { AnyView(PagePropertiesSheet()) }
        r.dialog(OrganizeDialog.boxes) { AnyView(PageBoxesSheet()) }

        // `--organize` opens the first document in Organize pages (the upstream app's flag). It runs from
        // the notice registry, the first hook that sees the model with a document open.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--organize") {
            NoticeRegistry.add("organize-launch", priority: 1_000) { model, _ in
                guard !OrganizeLaunch.done else { return nil }
                OrganizeLaunch.done = true
                DispatchQueue.main.async {
                    Organize.open(model)
                    #if DEBUG
                    // Screenshot automation: `--organize-dialog <key>` also shows one of the dialogs.
                    if let i = args.firstIndex(of: "--organize-dialog"), args.indices.contains(i + 1) {
                        model.run(args[i + 1])
                    }
                    #endif
                }
                return nil
            }
        }
    }
}

@MainActor
private enum OrganizeLaunch {
    static var done = false
}
