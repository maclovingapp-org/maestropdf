import AppKit
import SwiftUI

// MARK: - Hover

/// Tracks the pointer over a view, clearing on disappearance so no hover state goes stale (S03).
private struct HoverTracking: ViewModifier {
    @Binding var isHovered: Bool
    func body(content: Content) -> some View {
        content
            .onHover { isHovered = $0 }
            .onDisappear { isHovered = false }
    }
}

extension View {
    func trackingHover(_ isHovered: Binding<Bool>) -> some View {
        modifier(HoverTracking(isHovered: isHovered))
    }
}

// MARK: - Icon buttons

/// An icon button with a circular hover surface; selected, it is an ink circle with the icon
/// reversed out. The symbol is centred in a fixed slot so hover, press and selection never move it.
struct IconButton: View {
    let symbol: String
    let help: LocalizedStringKey
    var size: CGFloat = Metrics.iconButton
    var symbolSize: CGFloat = 14
    var isSelected = false
    var resting: Color = .clear
    let action: () -> Void

    init(_ symbol: String, help: LocalizedStringKey, size: CGFloat = Metrics.iconButton, symbolSize: CGFloat = 14, isSelected: Bool = false, resting: Color = .clear, action: @escaping () -> Void) {
        self.symbol = symbol
        self.help = help
        self.size = size
        self.symbolSize = symbolSize
        self.isSelected = isSelected
        self.resting = resting
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(icon: symbol)
                .font(.system(size: symbolSize, weight: .regular))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(IconButtonStyle(isSelected: isSelected, resting: resting))
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct IconButtonStyle: ButtonStyle {
    var isSelected = false
    /// The fill at rest; the rail's buttons are light circles, most others are clear.
    var resting: Color = .clear
    var shape: AnyShape = AnyShape(Circle())
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isSelected ? AnyShapeStyle(Palette.onAccent) : AnyShapeStyle(.primary))
            .opacity(isEnabled ? 1 : 0.35)
            .background {
                shape.fill(isSelected ? Palette.accent : resting)
                    .overlay { shape.fill(fill(pressed: configuration.isPressed)) }
            }
            .trackingHover($isHovered)
            .animation(Motion.hover, value: isHovered)
    }

    private func fill(pressed: Bool) -> Color {
        if isSelected { return .clear }
        guard isEnabled else { return .clear }
        if pressed { return Palette.hover.opacity(1.4) }
        return isHovered ? Palette.hover : .clear
    }
}

// MARK: - Bar controls (dark capsules on the black top bar)

/// A group of related bar buttons in one capsule.
struct BarGroup<Content: View>: View {
    var height: CGFloat = Metrics.barControlHeight
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 3)
            .frame(height: height)
            .frameWell()
    }
}

/// A button inside a `BarGroup`: capsule hover surface inset 3 pt (36 - 2 * 3 = 30 pt).
struct BarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.body)
            .padding(.horizontal, 8)
            .frame(minWidth: Metrics.barControlHeight - 6, minHeight: Metrics.barControlHeight - 6)
            .opacity(isEnabled ? 1 : 0.35)
            .background(fill(pressed: configuration.isPressed), in: Capsule())
            .contentShape(Capsule())
            .trackingHover($isHovered)
            // The same hover fade and press darkening as `IconButtonStyle`, so one bar never
            // answers the pointer at two speeds.
            .animation(Motion.hover, value: isHovered)
    }

    private func fill(pressed: Bool) -> Color {
        guard isEnabled else { return .clear }
        if pressed { return Palette.hover.opacity(1.4) }
        return isHovered ? Palette.hover : .clear
    }
}

/// An icon-only bar button with tooltip and accessibility label.
struct BarIconButton: View {
    let symbol: String
    let help: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(icon: symbol).font(.system(size: 14))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(BarButtonStyle())
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

// MARK: - Capsule selector

/// A horizontal capsule track with a capsule selection, inset equally on every side
/// (selected height = track height - 2 * inset). Used for the mode bar and inspector tabs.
struct CapsuleSelector<Item: Hashable & Identifiable>: View {
    let items: [Item]
    @Binding var selection: Item
    var trackHeight: CGFloat = Metrics.barControlHeight
    var inset: CGFloat = 3
    let label: (Item) -> Text
    var help: ((Item) -> Text)?

    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                let isSelected = item == selection
                Button {
                    withAnimation(Motion.respecting(reduceMotion, Motion.selection)) { selection = item }
                } label: {
                    // The bold width is reserved invisibly, so selecting a segment never resizes it (A04).
                    ZStack {
                        label(item).font(Typography.bodyEmphasis).hidden()
                        label(item)
                            .font(isSelected ? Typography.bodyEmphasis : Typography.body)
                            .foregroundStyle(isSelected ? AnyShapeStyle(Palette.onAccent) : AnyShapeStyle(.secondary))
                    }
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .frame(height: trackHeight - 2 * inset)
                        .background {
                            if isSelected {
                                Capsule().fill(Palette.accent)
                                    .matchedGeometryEffect(id: "selection", in: namespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
                .help(help?(item) ?? label(item))
            }
        }
        .padding(inset)
        .frame(height: trackHeight)
        .background { Capsule().fill(Palette.track).overlay { LitEdge(shape: Capsule()) } }
    }
}

// MARK: - Compact navigation row

/// The shared compact row for left navigation and Settings categories: the icon, in a pastel circle
/// when its tool family has a colour, then the label. Selected, the row is ink with reversed text.
struct CompactRow<Trailing: View>: View {
    let symbol: String
    var tint: Pastel?
    let title: String
    var isSelected = false
    var isDimmed = false
    @ViewBuilder var trailing: Trailing

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Metrics.rowIconGap) {
            if let tint {
                PastelIcon(symbol: symbol, pastel: tint)
            } else {
                Image(icon: symbol)
                    .font(.system(size: Metrics.rowSymbolSize))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(width: Metrics.rowIconColumn, alignment: .center)
            }
            Text(title)
                .font(isSelected ? Typography.bodyEmphasis : Typography.bodyMedium)
                .foregroundStyle(isDimmed ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 6)
        .frame(minHeight: Metrics.rowHeight)
        .onInk(isSelected)
        .background {
            let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            if isSelected { shape.fill(Palette.accent) } else { shape.fill(isHovered ? Palette.hover.opacity(0.7) : .clear) }
        }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .trackingHover($isHovered)
        .help(title)
    }
}

extension CompactRow where Trailing == EmptyView {
    init(symbol: String, tint: Pastel? = nil, title: String, isSelected: Bool = false, isDimmed: Bool = false) {
        self.init(symbol: symbol, tint: tint, title: title, isSelected: isSelected, isDimmed: isDimmed) { EmptyView() }
    }
}

// MARK: - Panels

/// The header shared by the left tools panel and the right inspector panels.
struct PanelHeader<Leading: View, Trailing: View>: View {
    let title: String
    var count: String?
    var subtitle: String?
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            leading
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // The title keeps its full width; the trailing buttons are fixed-size.
                    Text(title).font(Typography.title).lineLimit(1).fixedSize()
                    if let count { Text(count).font(Typography.body).foregroundStyle(.secondary).monospacedDigit() }
                }
                if let subtitle { Text(subtitle).font(Typography.secondary).foregroundStyle(.secondary) }
            }
            .help(title)
            .layoutPriority(1)
            Spacer(minLength: 2)
            HStack(spacing: 0) { trailing }.fixedSize()
        }
        .frame(minHeight: Metrics.panelHeaderHeight)
    }
}

extension PanelHeader where Leading == EmptyView {
    init(title: String, count: String? = nil, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.init(title: title, count: count, subtitle: subtitle, leading: { EmptyView() }, trailing: trailing)
    }
}

/// The inspector: an inset, rounded, flat panel. Its width is reserved by the parent
/// layout; it never overlays the canvas.
struct InspectorPanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        // The surrounding group (MainWindow.inspectorGroup) owns the fill and the clip.
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// An uppercase-free section heading (11 pt semibold, secondary).
struct SectionHeading: View {
    let title: String
    var body: some View {
        Text(title)
            .font(Typography.sectionHeading)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// An empty state sized to its pane: symbol, message, optional detail.
struct EmptyStateView: View {
    let symbol: String
    let message: String
    var detail: String?
    var body: some View {
        VStack(spacing: 8) {
            PastelIcon(symbol: symbol, pastel: .cyan, size: 52).padding(.bottom, 4).accessibilityHidden(true)
            Text(message).font(Typography.bodyMedium).multilineTextAlignment(.center)
            if let detail { Text(detail).font(Typography.secondary).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Buttons with text

/// A capsule push button: soft grey, or ink for the one primary action.
struct PillButton: View {
    let title: String
    var symbol: String?
    var isPrimary = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(isPrimary ? .pillPrimary : .pill)
    }

    @ViewBuilder private var label: some View {
        if let symbol { Label(title, icon: symbol).lineLimit(1) } else { Text(title).lineLimit(1) }
    }
}

// MARK: - Search field

struct BarSearchField: View {
    @Binding var text: String
    var prompt: String
    var height: CGFloat = Metrics.barControlHeight
    var shortcutHint: String?
    var focus: FocusState<Bool>.Binding
    var fill: Color = Palette.field
    var onSubmit: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(icon: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(focus)
                .onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(icon: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            } else if let shortcutHint {
                Text(shortcutHint).font(Typography.secondary).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .background(fill, in: Capsule())
    }
}

// MARK: - Side panel content

/// A vertical scroller only as tall as its content, which scrolls once its parent offers less.
/// Side panels use it so the floating panel hugs its rows (owner request, 2026-11-21).
struct HuggingScrollView<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: contentHeight > 0 ? contentHeight : nil)
    }
}

/// The filter at the top of a side panel that lists many items (more than `threshold`).
/// Esc clears it.
struct PanelFilterField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    /// Panels with more rows than this show the filter.
    static let threshold = 12

    var body: some View {
        BarSearchField(text: $text, prompt: String(localized: "Filter"), height: 28, focus: $focused)
            .onExitCommand { text = "" }
            .accessibilityLabel("Filter")
            .padding(.horizontal, Metrics.rowInset)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    /// Whether `label` matches the filter (an empty filter matches everything).
    static func matches(_ label: String, _ filter: String) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || label.localizedStandardContains(q)
    }
}

/// The row shown when a filter matches nothing.
struct NoFilterMatches: View {
    var body: some View {
        Text("No matches").font(Typography.body).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 8)
    }
}

// MARK: - Notice bar

struct NoticeBar<Actions: View>: View {
    let symbol: String
    var symbolColor: Color = Palette.accent
    let message: String
    var onDismiss: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                icon
                Text(message).font(Typography.body).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                actions.controlSize(.small).buttonStyle(.pill).fixedSize()
                dismiss
            }
            // Narrow: the message wraps on its own line and the actions sit under it.
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).font(Typography.body).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) { actions.controlSize(.small).buttonStyle(.pill) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                dismiss
            }
            .padding(.vertical, 8)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: Metrics.noticeHeight)
        // Rounded wherever it sits (Home's Reopen bar too, not only inside the document view).
        .pastel(.status(symbolColor), in: RoundedRectangle(cornerRadius: Metrics.controlRadius + 2, style: .continuous))
    }

    private var icon: some View {
        Image(icon: symbol).foregroundStyle(.primary).frame(width: 18)
    }

    @ViewBuilder private var dismiss: some View {
        if let onDismiss {
            IconButton("xmark", help: "Dismiss", size: 24, symbolSize: 11, action: onDismiss)
        }
    }
}

// MARK: - Horizontal overflow with state-driven edge fades

/// A horizontal scroller that fades an edge only while more content exists beyond it, and never
/// at a reached limit (V05 owner-approved overflow cue). The fade is a mask on the viewport, so it
/// adapts to any background and never intercepts input.
struct EdgeFadeScrollView<Content: View>: View {
    var fadeWidth: CGFloat = Metrics.edgeFadeWidth
    /// Size to the content when it fits (instead of taking all offered width).
    var hugsContent = false
    @ViewBuilder var content: Content

    @State private var offset: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0
    @Environment(\.layoutDirection) private var direction

    private let tolerance: CGFloat = 0.5

    var body: some View {
        ScrollView(.horizontal) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                // The fade masks only the content, pinned to the visible part, so the scroller and
                // focus rings outside the content stay untouched (S6 overflow).
                .mask(alignment: .leading) {
                    mask.frame(width: max(viewportWidth, 1)).offset(x: clamped)
                }
        }
        .scrollIndicators(.automatic)
        .frame(maxWidth: hugsContent ? contentWidth : .infinity)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, new in offset = new }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
    }

    private var maximumOffset: CGFloat { max(0, contentWidth - viewportWidth) }
    private var clamped: CGFloat { min(max(offset, 0), maximumOffset) }
    private var showLeading: Bool { clamped > tolerance }
    private var showTrailing: Bool { clamped < maximumOffset - tolerance }

    private var mask: some View {
        // One gradient, not three pieces: pieces meet on fractional points and leave hairline seams.
        let fade = viewportWidth > 0 ? min(fadeWidth / viewportWidth, 0.25) : 0
        return LinearGradient(stops: [
            .init(color: .black.opacity(showLeading ? 0 : 1), location: 0),
            .init(color: .black, location: fade),
            .init(color: .black, location: 1 - fade),
            .init(color: .black.opacity(showTrailing ? 0 : 1), location: 1),
        ], startPoint: .leading, endPoint: .trailing)
        .animation(Motion.hover, value: showLeading)
        .animation(Motion.hover, value: showTrailing)
    }
}

// MARK: - Badges and chips

struct Chip: View {
    let text: String
    var fill: Color = Palette.hover
    var foreground: Color = .secondary
    var body: some View {
        Text(text)
            .font(Typography.secondaryEmphasis)
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(fill, in: Capsule())
    }
}

// MARK: - Slider with exact value

/// A slider paired with an editable value field (F04), bound to one clamped value. `logarithmic`
/// maps the slider track logarithmically (font sizes); the field always edits the real value.
struct SliderField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var unit: String = ""
    var fractionDigits = 0
    var logarithmic = false

    var body: some View {
        HStack(spacing: 8) {
            Slider(value: trackBinding, in: trackRange) { Text(title) }
                .labelsHidden()
            HStack(spacing: 2) {
                TextField(title, value: fieldBinding, format: .number.precision(.fractionLength(0...fractionDigits)))
                    .textFieldStyle(.soft)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .monospacedDigit()
                if !unit.isEmpty { Text(unit).font(Typography.secondary).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private func clamp(_ v: Double) -> Double {
        var v = min(max(v, range.lowerBound), range.upperBound)
        if let step, step > 0 { v = (v / step).rounded() * step }
        return v
    }

    private var trackRange: ClosedRange<Double> {
        logarithmic ? log(max(range.lowerBound, 0.0001))...log(range.upperBound) : range
    }

    private var trackBinding: Binding<Double> {
        Binding(
            get: { logarithmic ? log(max(value, 0.0001)) : value },
            set: { value = clamp(logarithmic ? exp($0) : $0) })
    }

    private var fieldBinding: Binding<Double> {
        Binding(get: { value }, set: { value = clamp($0) })
    }
}
