import SwiftUI

/// The frame every Maestro PDF dialog shares: a header with the icon in a pastel circle, a title and
/// a one-line explanation; the dialog's own content; and a footer with the buttons at the trailing
/// edge (Esc cancels, Return runs the primary action).
struct DialogScaffold<Content: View, Footer: View>: View {
    let symbol: String
    var tint: Pastel = .cyan
    let title: String
    var subtitle: String?
    var width: CGFloat = 520
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DialogHeader(symbol: symbol, tint: tint, title: title, subtitle: subtitle)
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.top, DialogMetrics.inset)
                .padding(.bottom, 14)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            HStack(spacing: 8) {
                footer
            }
            .controlSize(.large)
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.vertical, 14)
        }
        .frame(width: width)
        .appStyle()
        .background(alignment: .top) { PageLight(colours: [tint], height: 130) }
        .background(Palette.window)
    }
}

enum DialogMetrics {
    /// The dialog's outer inset, shared by the header, content and footer.
    static let inset: CGFloat = 20
}

/// The dialog header: the icon in a pastel circle, the title, and one line of explanation.
struct DialogHeader: View {
    let symbol: String
    var tint: Pastel = .cyan
    let title: String
    var subtitle: String?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PastelIcon(symbol: symbol, pastel: tint, size: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Typography.title)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(Typography.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// The standard footer: an optional leading view, then Cancel and the primary action at the
/// trailing edge.
struct DialogButtons: View {
    var cancelTitle: String = String(localized: "Cancel")
    var showsCancel = true
    let primaryTitle: String
    var primaryEnabled = true
    var destructive = false
    let cancel: () -> Void
    let primary: () -> Void

    var body: some View {
        Spacer(minLength: 0)
        if showsCancel {
            Button(cancelTitle, action: cancel).keyboardShortcut(.cancelAction)
        } else {
            // A close-only dialog still closes on Esc.
            Button(cancelTitle, action: cancel)
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        Button(primaryTitle, role: destructive ? .destructive : nil, action: primary)
            .keyboardShortcut(.defaultAction)
            .buttonStyle(destructive ? .pillDanger : .pillPrimary)
            .disabled(!primaryEnabled)
    }
}

/// A key drawn as a keycap ("⌘", "G", "Esc").
struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Typography.secondaryMedium.monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .background(Palette.track, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// A shortcut ("⌘G / ⇧⌘G", "Double-click") as keycaps: modifiers one cap each, alternatives
/// separated by a quiet slash.
struct KeyCombo: View {
    let keys: String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(Self.alternatives(keys).enumerated()), id: \.offset) { index, caps in
                if index > 0 { Text("/").font(Typography.secondary).foregroundStyle(.tertiary) }
                HStack(spacing: 3) {
                    ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in Keycap(text: cap) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(keys))
    }

    static let modifiers: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]

    /// "⌘G / ⇧⌘G" → [["⌘", "G"], ["⇧", "⌘", "G"]]; words stay one cap ("Double-click").
    static func alternatives(_ keys: String) -> [[String]] {
        keys.components(separatedBy: " / ")
            .flatMap { $0.components(separatedBy: ", ") }
            .map { combo -> [String] in
                let trimmed = combo.trimmingCharacters(in: .whitespaces)
                var caps: [String] = []
                var rest = Substring(trimmed)
                while let first = rest.first, modifiers.contains(first), rest.count > 1 {
                    caps.append(String(first))
                    rest = rest.dropFirst()
                }
                if !rest.isEmpty { caps.append(String(rest)) }
                return caps
            }
    }
}
