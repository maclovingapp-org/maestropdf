import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Continuity Camera: File › Import from iPhone or iPad (Take Photo, Scan Documents). macOS fills
/// the item's submenu; a scan arrives as a PDF and a photo as an image, and either opens as a new
/// document (a photo becomes a one-page PDF).
@MainActor
enum ContinuityCamera {
    private static let responder = ImportResponder()

    private static var watching = false

    /// Adds the system item to the File menu, after "Open…", and joins the responder chain so
    /// macOS offers the iPhone or iPad. Safe to call again (the menu is rebuilt by SwiftUI).
    static func install(_ model: AppModel) {
        responder.model = model
        if NSApp.nextResponder !== responder {
            responder.nextResponder = NSApp.nextResponder
            NSApp.nextResponder = responder
        }
        addItem()
        // SwiftUI rebuilds the menu bar as commands change: after each event the item is put back
        // if it went (a look at one menu; nothing happens while it is there).
        guard !watching else { return }
        watching = true
        NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { addItem() }
        }
    }

    private static func addItem() {
        guard let file = NSApp.mainMenu?.items.first(where: { $0.submenu?.title == "File" })?.submenu,
              !file.items.contains(where: { $0.identifier == NSMenuItem.importFromDeviceIdentifier }) else { return }
        let item = NSMenuItem(title: String(localized: "Import from iPhone or iPad"), action: nil, keyEquivalent: "")
        item.identifier = NSMenuItem.importFromDeviceIdentifier
        let after = file.items.firstIndex { $0.title.hasPrefix("Open") && !$0.title.contains("Recent") } ?? 0
        file.insertItem(item, at: min(after + 1, file.items.count))
    }

    final class ImportResponder: NSResponder, NSServicesMenuRequestor {
        weak var model: AppModel?

        override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
            if sendType == nil, let returnType, ImportResponder.accepted.contains(returnType) { return self }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        static let accepted: [NSPasteboard.PasteboardType] = [.pdf, .tiff, .png, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]

        nonisolated func readSelection(from pasteboard: NSPasteboard) -> Bool {
            nonisolated(unsafe) let board = pasteboard
            return MainActor.assumeIsolated { read(board) }
        }

        nonisolated func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }

        private func read(_ pasteboard: NSPasteboard) -> Bool {
            // The front window takes the scan, whichever window started it.
            guard let model = AppWindows.shared.front ?? model else { return false }
            if let pdf = pasteboard.data(forType: .pdf) {
                model.openNew(name: String(localized: "Scan.pdf"), bytes: pdf)
                return true
            }
            // A photo: as PNG, which the engine turns into a one-page PDF.
            guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
            do {
                let summary = try model.engine.openConverted(name: String(localized: "Photo.png"), bytes: png)
                model.adopt(summary)
                return true
            } catch {
                model.errorMessage = error.userMessage
                return false
            }
        }
    }
}

/// A button that offers the iPhone or iPad's camera and sketch (Continuity Camera) and hands back
/// what comes in as PNG data. An AppKit view behind the button takes the keyboard focus while
/// the menu shows, so the picture comes to it, not to File › Import (which would open it as a
/// document).
struct DevicePhotoButton: View {
    let title: String
    let onImage: (Data) -> Void
    @State private var anchor = Anchor()

    var body: some View {
        Button { anchor.view?.showDevices() } label: { Label(title, icon: "iphone") }
            .buttonStyle(.pill)
            .background(AnchorView(anchor: anchor, onImage: onImage))
    }

    @MainActor final class Anchor {
        weak var view: Requestor?
    }

    private struct AnchorView: NSViewRepresentable {
        let anchor: Anchor
        let onImage: (Data) -> Void

        func makeNSView(context: Context) -> Requestor {
            let view = Requestor()
            view.onImage = onImage
            anchor.view = view
            return view
        }

        func updateNSView(_ view: Requestor, context: Context) {
            view.onImage = onImage
            anchor.view = view
        }
    }

    final class Requestor: NSView, NSServicesMenuRequestor {
        var onImage: ((Data) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        func showDevices() {
            window?.makeFirstResponder(self)
            let menu = NSMenu()
            let item = NSMenuItem(title: String(localized: "Import from iPhone or iPad"), action: nil, keyEquivalent: "")
            item.identifier = NSMenuItem.importFromDeviceIdentifier
            menu.addItem(item)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        }

        override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
            if sendType == nil, let returnType, ContinuityCamera.ImportResponder.accepted.contains(returnType), returnType != .pdf { return self }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        nonisolated func readSelection(from pasteboard: NSPasteboard) -> Bool {
            nonisolated(unsafe) let board = pasteboard
            return MainActor.assumeIsolated {
                guard let image = NSImage(pasteboard: board), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
                onImage?(png)
                return true
            }
        }

        nonisolated func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
    }
}
