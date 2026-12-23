import SwiftUI

/// Home's Folders section (`home/folders_ui.rs`): the newest PDFs in folders the user pinned,
/// listed off the main thread and again every few seconds while Home shows.
struct FoldersSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let home = model.home
        VStack(alignment: .leading, spacing: 0) {
            HomeSectionHeader(title: String(localized: "Folders"), emoji: "🗂️") {
                Button { model.pinFolderDialog() } label: {
                    Label("Pin a folder…", icon: Symbols.name(for: "folder-plus"))
                }
                .buttonStyle(.pill)
                .controlSize(.small)
            }
            .padding(.bottom, 4)
            if model.pinnedFolders.isEmpty {
                Text("Pin a folder to list its newest PDFs here, such as where your scanner or a synced cloud drive saves them.")
                    .font(Typography.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.pinnedFolders, id: \.self) { folder in
                PinnedFolderView(folder: folder, listing: home.listings[folder])
                    .padding(.top, 6)
            }
        }
        .task(id: model.pinnedFolders) {
            // Rescan while Home shows.
            while !Task.isCancelled {
                model.home.refreshFolders(model.pinnedFolders)
                try? await Task.sleep(for: .seconds(model.home.limits.rescanSeconds))
            }
        }
    }
}

private struct PinnedFolderView: View {
    @Environment(AppModel.self) private var model
    let folder: String
    let listing: FolderListing?

    var body: some View {
        let name = folderName(folder: folder)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(icon: Symbols.name(for: "folder")).font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                Text(name).font(Typography.bodyEmphasis).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                    .help(folder)
                Text(folderLocation(folder: folder, home: nil))
                    .font(Typography.secondary).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(folder)
                Spacer(minLength: 8)
                Button { model.unpinFolder(folder) } label: {
                    Label("Unpin", icon: "xmark")
                }
                .buttonStyle(.pill)
                .controlSize(.small)
                .accessibilityLabel("Unpin \(name)")
            }
            content
        }
    }

    @ViewBuilder private var content: some View {
        if let listing {
            if listing.unavailable {
                note("This folder isn't available right now. It may have moved, or its drive or cloud sync is offline.")
            } else if listing.files.isEmpty {
                note("No PDFs in this folder yet")
            } else {
                files(listing)
            }
        } else {
            note("Looking for PDFs…")
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(Typography.body).foregroundStyle(.secondary).padding(.top, 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func files(_ listing: FolderListing) -> some View {
        let shownLimit = Int(model.home.limits.shown)
        let expanded = model.home.expandedFolders.contains(folder)
        let shown = expanded ? listing.files.count : min(listing.files.count, shownLimit)
        ForEach(listing.files.prefix(shown), id: \.path) { file in
            FolderFileRow(file: file)
        }
        let more = listing.files.count - shown
        let capped = Int(listing.total) > listing.files.count
        if more > 0 || (expanded && (listing.files.count > shownLimit || capped)) {
            HStack(spacing: 8) {
                if more > 0 || listing.files.count > shownLimit {
                    Button(expanded ? String(localized: "Show less") : String(localized: "Show \(more) more")) {
                        if expanded { model.home.expandedFolders.remove(folder) } else { model.home.expandedFolders.insert(folder) }
                    }
                    .buttonStyle(.textLink)
                }
                if expanded, capped {
                    Text("The newest \(listing.files.count) of \(listing.total) PDFs").font(Typography.body).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 30)
            .padding(.top, 2)
        }
    }
}

private struct FolderFileRow: View {
    @Environment(AppModel.self) private var model
    let file: FolderFile
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            PastelIcon(symbol: Symbols.name(for: "file-text"), pastel: .sky)
                .frame(width: 20, height: 20)
            Text(file.name).font(Typography.bodyMedium).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 16)
            Text(detail).font(Typography.secondary).foregroundStyle(.secondary).fixedSize()
        }
        .padding(.leading, 32)
        .padding(.trailing, 12)
        .frame(height: 38)
        .background(isHovered ? Palette.hover.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onTapGesture { model.openRecent(path: file.path) }
        // Assistive input (VoiceOver, Switch Control) activates it like a click.
        .accessibilityAction { model.openRecent(path: file.path) }
        .trackingHover($isHovered)
        .help(file.path)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.openRecent(path: file.path) }
    }

    private var detail: String {
        let size = HomeFormat.size(file.size)
        guard let modified = file.modified else { return size }
        return String(localized: "\(HomeFormat.ago(modified))  ·  \(size)")
    }
}
