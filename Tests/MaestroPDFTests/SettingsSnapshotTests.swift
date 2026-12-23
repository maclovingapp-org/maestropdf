import AppKit
import SwiftUI
import Testing
@testable import MaestroPDF

/// Offscreen renders of every Settings category, light and dark, in a titled full-size-content
/// window like the real one (never shown on screen). Runs only when `HOME_SNAPSHOTS` names a folder.
@MainActor
struct SettingsSnapshotTests {
    @Test(.enabled(if: MergeTests.folder != nil)) func settingsSnapshots() throws {
        guard let folder = MergeTests.folder?.appendingPathComponent("settings") else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = AppModel()
        DialogsSettings.register()
        for category in SettingsRegistry.categories {
            for dark in [false, true] {
                let host = NSHostingView(rootView: SettingsWindow(selection: category.id).environment(model))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 560),
                                      styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.titlebarAppearsTransparent = true
                window.appearance = host.appearance
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(category.id)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}

/// Every dialog and sheet, light and dark, through the app's own exporter (`DialogSnapshots`) without
/// launching the app for it. Runs only when `DIALOG_SNAPSHOTS` names a folder.
@MainActor
struct DialogSnapshotTests {
    private nonisolated static let folder = ProcessInfo.processInfo.environment["DIALOG_SNAPSHOTS"].map { URL(fileURLWithPath: $0) }

    @Test(.enabled(if: folder != nil)) func dialogSnapshots() async throws {
        let folder = try #require(Self.folder)
        await DialogSnapshots.write(to: folder, pdf: nil, model: AppModel())
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.contains { $0.hasSuffix("-light.png") })
        #expect(files.contains { $0.hasSuffix("-dark.png") })
        #expect(try !OnboardingContent.writeSnapshots(to: folder.appendingPathComponent("onboarding")).isEmpty)
    }
}
