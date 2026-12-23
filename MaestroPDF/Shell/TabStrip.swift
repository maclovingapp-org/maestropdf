import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// A document tab in the top bar (`TopBar`).
struct DocumentTabChip: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab
    @State private var dropTargeted = false

    var body: some View {
        TabChip(
            title: tab.title,
            symbol: "doc.text",
            isSelected: model.activeTabID == tab.id,
            isDirty: tab.isDirty,
            onSelect: { model.activate(tab.id) },
            onClose: { model.requestClose(tab.id) }
        )
        .help(tab.url?.path ?? tab.title)
        // Drag a tab onto another (in this window or another): merge the two documents, or move
        // the tab there. Dropped outside the tab strips, it gets its own window (`TopBar`).
        .draggable(containerItemID: tab.id)
        .dropDestination(for: TabDragItem.self) { items, _ in
            guard let dragged = items.first?.id, dragged != tab.id, model.anyTab(dragged) != nil else { return false }
            model.tabDropOffer = TabDropOffer(dragged: dragged, target: tab.id)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                Capsule().strokeBorder(Palette.accent, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .contextMenu {
            Button("Close Tab") { model.requestClose(tab.id) }
            Button("Reopen Closed Tab") { model.reopenClosedTab() }.disabled(model.closedTabs.isEmpty)
            if let url = tab.url {
                Divider()
                Button("Rename…") { model.renameDocument(tab) }
                Button("Move To…") { model.moveDocument(tab) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if model.tabs.count > 1 {
                Divider()
                Button("Move Tab to New Window") { model.moveTabToNewWindow(tab.id) }
                Button("Merge All Open Documents…") { model.mergeOpenDocuments() }
            }
        }
    }
}

/// One tab: a capsule with icon, title, unsaved dot and a close button that appears on hover.
struct TabChip: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let isDirty: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(icon: symbol).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 14)
            Text(title).font(isSelected ? Typography.bodyMedium : Typography.body).lineLimit(1).truncationMode(.middle)
            ZStack {
                // Unsaved documents keep their dot, also when selected, until the pointer is over the tab.
                if isHovered || (isSelected && !isDirty) {
                    Button(action: onClose) {
                        Image(icon: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 16, height: 16)
                    }
                    .buttonStyle(IconButtonStyle())
                    .help("Close Tab")
                    .accessibilityLabel("Close \(title)")
                } else if isDirty {
                    Circle().fill(.secondary).frame(width: 6, height: 6).accessibilityLabel("Edited")
                }
            }
            .frame(width: 16, height: 16)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(minWidth: Metrics.tabMinWidth, maxWidth: Metrics.tabMaxWidth, minHeight: Metrics.tabHeight)
        .onInk(isSelected)
        .background {
            if isSelected { Capsule().fill(Palette.accent) } else { Capsule().fill(isHovered ? Palette.hover.opacity(0.6) : .clear) }
        }
        .contentShape(Capsule())
        .onTapGesture(perform: onSelect)
        .trackingHover($isHovered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(isDirty ? Text("Edited") : Text(""))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { onSelect() }
        .accessibilityAction(named: "Close", onClose)
    }
}

/// A non-interactive region that moves the window when dragged and zooms it on double-click.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// Gives the main window an empty unified toolbar, so its title bar is as tall as the top bar and
/// macOS centres the traffic lights in it, the way it does in Finder or Mail. Without one, a
/// hidden title bar keeps the 28 pt strip and the lights sit high above the bar's centre line.
struct TitlebarToolbar: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.toolbar == nil else { return }
            let toolbar = NSToolbar(identifier: "MaestroMainWindowToolbar")
            toolbar.showsBaselineSeparator = false
            toolbar.allowsUserCustomization = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}
}

extension UTType {
    /// A document tab being dragged (declared in Info.plist). Private, so Finder and other apps
    /// don't take a tab dragged out of the window (as a text clipping, say).
    static let maestroTab = UTType(exportedAs: "com.macloving.maestropdf.tab")
}

/// A tab being dragged in a tab strip: its document id, readable by every window of the app.
struct TabDragItem: Transferable, Identifiable, Equatable, Sendable {
    let id: UInt64

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .maestroTab) { item in
            Data(String(item.id).utf8)
        } importing: { data in
            guard let id = UInt64(String(decoding: data, as: UTF8.self)) else { throw CocoaError(.coderReadCorrupt) }
            return TabDragItem(id: id)
        }
    }
}

/// One tab dropped on another, waiting for Merge or Move.
struct TabDropOffer: Equatable {
    let dragged: UInt64
    let target: UInt64
}

extension AppModel {
    /// Merge the dropped-on document and the dragged one (in that order) on the Merge PDFs page.
    func mergeTabs(_ offer: TabDropOffer) {
        home.combine.bind(self)
        home.combine.addOpenDocuments([offer.target, offer.dragged])
        openCombineTab()
    }

    /// Move the dragged tab to the dropped-on tab's place (from this window or another).
    func moveTab(_ offer: TabDropOffer) {
        guard let to = tabs.firstIndex(where: { $0.id == offer.target }) else { return }
        receiveTab(offer.dragged, at: to)
    }
}
