import SwiftUI

// Measure, compare, accessibility, guided actions, stamps, tags, JavaScript.

extension CommandRouter {
    static func registerReviewToolsCommands(_ r: CommandRouter) {
        // Measure objects (upstream `measure_ui::command`): each opens the panel; the tools start measuring.
        for id in ["measure.distance", "measure.perimeter", "measure.area", "measure.scale", "measure.info", "measure.snap", "measure.export"] {
            r.on(id) { MeasureActions.command($0, id) }
        }
        r.toolPanel("measure") { AnyView(MeasurePanel()) }
        r.pageOverlay("measure") { AnyView(MeasureOverlay(context: $0)) }

        // Add a stamp: the palette, then a click on the page.
        r.on("comment.stamp") { m in
            m.allToolsExpanded = false
            m.leftPanel = .tool("stamp")
            m.leftOpen = true
        }
        r.toolPanel("stamp") { AnyView(StampPanel()) }
        r.pageOverlay("stamp") { AnyView(StampOverlay(context: $0)) }
        r.dialog("review.create_stamp") { AnyView(CreateStampSheet()) }

        // Compare files.
        r.on("doc.compare") { $0.activeDialog = "review.compare" }
        r.dialog("review.compare") { AnyView(CompareFilesSheet()) }
        r.rightPanel(.compare) { AnyView(ComparePanel()) }
        r.workspace("compare") { AnyView(CompareWorkspace()) }
        r.pageOverlay("compare") { AnyView(CompareShadingOverlay(context: $0)) }

        // Prepare for accessibility.
        r.on("a11y.check") { A11yActions.start($0) }
        r.on("a11y.find_untagged") { A11yActions.findUntagged($0) }
        r.on("a11y.report") { A11yActions.showReport($0) }
        r.on("a11y.autotag") { A11yActions.autotag($0) }
        r.on("a11y.autotag_fields") { A11yActions.autotagFields($0) }
        r.on("a11y.alt_text") { A11yActions.startAltText($0) }
        r.on("a11y.tags") { m in
            m.rightPanel = .tags
            m.lastRightPanel = .tags
        }
        // "a11y.reading_options" is handled by another area (merge decision).
        r.rightPanel(.accessibility) { AnyView(AccessibilityPanel()) }
        r.rightPanel(.tags) { AnyView(TagsPanel()) }
        r.rightPanel(.assistant) { AnyView(AssistantPanel()) }
        r.on("ai.summary") { Assistant.open($0, summarize: true) }
        r.on("ai.ask") { Assistant.open($0, summarize: false) }
        r.dialog("review.a11y_options") { AnyView(A11yOptionsSheet()) }
        r.dialog("review.alt_text") { AnyView(AltTextSheet()) }
        r.pageOverlay("review.flash") { AnyView(FlashOverlay(context: $0)) }

        // Use guided actions.
        r.on("actions.wizard") { m in
            ReviewToolsStore.shared.wizardEditing = nil
            m.activeDialog = "review.action_wizard"
        }
        r.on("actions.distribution") { m in
            ReviewToolsStore.shared.wizardEditing = nil
            ReviewToolsStore.shared.wizardSelected = "Prepare for Distribution"
            m.activeDialog = "review.action_wizard"
        }
        r.on("actions.optimize_scans") { m in
            ReviewToolsStore.shared.wizardEditing = nil
            ReviewToolsStore.shared.wizardSelected = "Optimize Scanned Documents"
            m.activeDialog = "review.action_wizard"
        }
        r.dialog("review.action_wizard") { AnyView(ActionWizardSheet()) }

        // JavaScript.
        r.on("tools.js_console") { $0.activeDialog = "review.js_console" }
        r.on("tools.document_js") { m in
            ReviewToolsStore.shared.docScriptName = ""
            ReviewToolsStore.shared.docScript = ""
            m.activeDialog = "review.document_js"
        }
        r.dialog("review.js_console") { AnyView(JavaScriptConsoleSheet()) }
        r.dialog("review.document_js") { AnyView(DocumentJavaScriptsSheet()) }
        #if DEBUG
        r.pageOverlay("review.demo") { AnyView(ReviewToolsDemo(context: $0)) }
        #endif
    }
}
