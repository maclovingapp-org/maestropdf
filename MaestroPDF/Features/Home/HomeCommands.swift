import Foundation
import SwiftUI

// Home screen, Combine files page, Create a PDF, pinned tools and folders.

extension CommandRouter {
    static func registerHomeCommands(_ r: CommandRouter) {
        // Workspaces: Home (no document open) and the Combine files tab.
        r.workspace("home") { AnyView(HomeScreen()) }
        r.workspace("combine") { AnyView(CombinePage()) }

        // Dialogs.
        r.dialog(HomeDialogs.pinTools) { AnyView(PinToolsSheet()) }
        r.dialog(HomeDialogs.createImages) { AnyView(CreateImagesSheet()) }

        // Merge PDFs (File ▸ Merge PDFs… ⇧⌘M, the Merge PDFs tool and Home card; engine id `combine`).
        r.on("page.combine") { m in
            m.home.combine.bind(m)
            m.openCombineTab()
        }

        // Create a PDF.
        r.on("create.blank") { CreatePDF.blank($0) }
        r.on("create.file") { CreatePDF.file($0) }
        r.on("create.multiple") { CreatePDF.multiple($0) }
        r.on("create.multiple_separate") { CreatePDF.separate($0) }
        r.on("create.images") { CreatePDF.images($0) }
        r.on("create.clipboard") { CreatePDF.clipboard($0) }

        // Recent files and pinned folders.
        r.on("file.open_recent") { m in
            // The command search runs commands without a submenu: open the most recent file.
            if let first = m.recentFiles.first { m.openRecent(path: first.path) } else { m.toast(String(localized: "No recent files")) }
        }
        r.on("file.clear_recent") { m in
            if m.recentFiles.isEmpty { m.toast(String(localized: "No recent files")) } else { m.clearRecent() }
        }
        r.on("file.pin_folder") { $0.pinFolderDialog() }

        // Undo and Redo follow the Combine files list while its tab shows (upstream
        // `ui/commands.rs` 82-105); otherwise they are the document's, as the shell has them.
        // Only the Combine case: the shell's own handler does the document's undo and fires the
        // history hooks.
        r.on("app.undo", when: { $0.combineShowing }) { $0.home.combine.undo() }
        r.on("app.redo", when: { $0.combineShowing }) { $0.home.combine.redo() }
    }
}
