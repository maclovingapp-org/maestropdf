import Foundation
import Testing
@testable import MaestroPDF

/// Maestro PDF shows only what works: no "planned" tools, no buttons that say "isn't available yet".
@MainActor
struct WorkingToolsTests {
    @Test func everyToolInAllToolsWorks() {
        let model = AppModel()
        for group in model.toolGroups {
            #expect(group.availability == .ready, "\(group.id) is not ready")
            for section in group.sections {
                for item in section.items {
                    #expect(item.availability == .ready, "\(item.command) is not ready")
                    #expect(model.router.handles(item.command), "\(item.label) (\(item.command)) does nothing")
                }
            }
        }
    }

    @Test func everyListedCommandWorks() {
        let model = AppModel()
        for command in model.commands where !AppMenuCommands.hidden.contains(command.id) {
            #expect(model.router.handles(command.id), "\(command.label) (\(command.id)) does nothing")
        }
    }
}
