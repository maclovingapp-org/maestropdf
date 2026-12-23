import AppKit
import SwiftUI
import Testing
@testable import MaestroPDF

/// Renders every Convert & Protect sheet offscreen in light and dark mode (real AppKit controls,
/// through an NSHostingView in a window) so their layout can be checked without driving the app.
/// The images go to `/tmp/maestro-cp-snapshots` when `MAESTRO_SNAPSHOTS` is set in the
/// environment (`TEST_RUNNER_MAESTRO_SNAPSHOTS=1 xcodebuild … test`).
@MainActor
struct ConvertProtectSnapshotTests {
    private var fixture: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Fixtures/showcase.pdf").standardized.path
    }

    @Test func sheetsLayOutInLightAndDark() throws {
        let model = AppModel()
        let summary = try model.engine.openFile(path: fixture, password: nil)
        let tab = DocumentTab(summary: summary, url: URL(fileURLWithPath: fixture), engine: model.engine)
        model.tabs.append(tab)
        model.activate(tab.id)
        CP.state.hidden = ((try? model.engine.hiddenInfo(document: tab.id)) ?? []).map { HiddenRow(id: $0.id, label: $0.label, count: $0.count, on: $0.count > 0) }
        CP.state.redactFound = 12
        CP.state.pdfaIssues = try model.engine.pdfaVerify(document: tab.id, part: 2)
        CP.state.protect.password = "Correct-Horse"

        let sheets: [(String, AnyView)] = [
            ("protect", AnyView(ProtectSheet())),
            ("unlock", AnyView(UnlockSheet())),
            ("security", AnyView(SecurityPropertiesSheet())),
            ("export-image", AnyView(ExportSheet())),
            ("optimize", AnyView(OptimizeSheet())),
            ("audit", AnyView(SpaceAuditSheet())),
            ("redact-pages", AnyView(RedactPagesSheet())),
            ("redact-search", AnyView(RedactSearchSheet())),
            ("redact-props", AnyView(RedactPropertiesSheet())),
            ("redact-apply", AnyView(RedactApplySheet())),
            ("remove-hidden", AnyView(RemoveHiddenSheet())),
            ("sanitize", AnyView(SanitizeSheet())),
            ("recognize", AnyView(RecognizeTextSheet())),
            ("review", AnyView(OcrReviewWorkspace().frame(width: 1240, height: 780))),
            ("enhance-scan", AnyView(EnhanceScanSheet())),
            ("pdfa", AnyView(PdfaSheet())),
            ("wizard", AnyView(ScanActionWizardSheet())),
            ("redact-panel", AnyView(RedactToolPanel().frame(width: 272, height: 520))),
            ("secured-notice", AnyView(SecuredNotice(tab: tab, info: try model.engine.securityInfo(document: tab.id)).frame(width: 900))),
            ("camera-bar", AnyView(CameraBar().padding(20))),
        ]
        let out = ProcessInfo.processInfo.environment["MAESTRO_SNAPSHOTS"] != nil ? URL(fileURLWithPath: "/tmp/maestro-cp-snapshots") : nil
        if let out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        for (name, view) in sheets {
            for dark in [false, true] {
                let size = render(view.environment(model), dark: dark, to: out?.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                #expect(size.width > 100 && size.height > 30, "\(name) has no size: \(size)")
            }
        }
    }

    private func render(_ view: some View, dark: Bool, to url: URL?) -> CGSize {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if let url, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        return size
    }
}
