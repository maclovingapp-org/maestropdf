import Foundation
import SwiftUI

// Document properties, print, keyboard shortcuts, word count, Settings, notices, recovery.

extension CommandRouter {
    static func registerDialogsCommands(_ r: CommandRouter) {
        r.on("file.properties") { m in m.openProperties(.description) }
        r.on("protect.properties") { m in m.openProperties(.security) }
        r.on("a11y.reading_options") { m in m.openProperties(.advanced) }
        r.on("print.dialog") { m in
            DialogsServices.shared.startSoon(m)
            guard m.activeTab != nil else { return }
            m.activeDialog = "print"
        }
        r.on("file.word_count") { m in
            guard m.activeTab != nil else { return }
            m.activeDialog = "word-count"
        }
        r.on("help.shortcuts") { m in
            DialogsServices.shared.startSoon(m)
            m.activeDialog = "shortcuts"
        }
        r.on("app.preferences") { m in
            DialogsServices.shared.startSoon(m)
            SettingsOpener.open()
        }

        r.dialog("properties") { AnyView(PropertiesSheet()) }
        r.dialog("print") { AnyView(PrintSheet()) }
        r.dialog("word-count") { AnyView(WordCountSheet()) }
        r.dialog("shortcuts") { AnyView(ShortcutsSheet()) }
        r.dialog("recovery") { AnyView(RecoverySheet()) }
        r.dialog("recovery-password") { AnyView(RecoveryPasswordSheet()) }

        DialogsSettings.register()
        DialogsNotices.register()
    }
}

extension AppModel {
    /// Document Properties at `tab` (upstream `Dialog::Properties(PropsTab)`).
    func openProperties(_ tab: PropertiesTab) {
        DialogsServices.shared.startSoon(self)
        guard activeTab != nil else { return }
        PropertiesTab.requested = tab
        activeDialog = "properties"
    }
}
