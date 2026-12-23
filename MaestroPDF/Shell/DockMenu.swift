import AppKit

/// The Dock icon's menu: the newest recent files, then Merge PDFs… and Split PDF…, so a job can
/// start without the window (owner request, 2026-11-21).
@MainActor
enum DockMenu {
    static let recentCount = 8

    static func make(_ model: AppModel) -> NSMenu {
        let menu = NSMenu()
        let recent = model.recentFiles.prefix(recentCount).filter { FileManager.default.fileExists(atPath: $0.path) }
        for file in recent {
            menu.addItem(Item(file.name) { [weak model] in
                bringForward()
                model?.openRecent(path: file.path)
            })
        }
        if !recent.isEmpty { menu.addItem(.separator()) }
        menu.addItem(Item(String(localized: "Merge PDFs…")) { [weak model] in
            bringForward()
            model?.run("page.combine")
        })
        menu.addItem(Item(String(localized: "Split PDF…")) { [weak model] in
            bringForward()
            model?.splitFromHome()
        })
        return menu
    }

    private static func bringForward() {
        NSApp.activate()
        MainWindowOpener.show()
    }

    /// A menu item that runs a closure.
    final class Item: NSMenuItem {
        private let perform: @MainActor @Sendable () -> Void

        init(_ title: String, perform: @escaping @MainActor @Sendable () -> Void) {
            self.perform = perform
            super.init(title: title, action: #selector(run), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("not used") }

        @objc private func run() {
            let perform = perform
            MainActor.assumeIsolated { perform() }
        }
    }
}
