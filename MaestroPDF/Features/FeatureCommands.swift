import Foundation
import SwiftUI

extension CommandRouter {
    /// Every feature area registers its handlers here, one line each. The functions live in the
    /// areas' own folders.
    static func registerFeatureCommands(_ router: CommandRouter) {
        // Order matters: later registrations win for a shared command id, and hotbar groups appear
        // in this order (Edit text & images before Fill & Sign, as in upstream).
        // Live Text first: the lowest page layer, under comments, fields and tools.
        router.pageOverlay("livetext") { AnyView(LiveTextOverlay(context: $0)) }
        registerHomeCommands(router)
        registerCommentsCommands(router)
        registerNavigationCommands(router)
        registerOrganizeCommands(router)
        registerFormsCommands(router)
        registerEditContentCommands(router)
        registerSigningCommands(router)
        registerConvertProtectCommands(router)
        registerDialogsCommands(router)
        registerReviewToolsCommands(router)
    }
}
