import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Measure objects (left panel): the tools, the reading, snapping and the drawing scale, and the
/// saved measurements (upstream `measure_ui::panel_body`).
struct MeasurePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ToolsPanelHeader(title: model.group("measure")?.label ?? String(localized: "Measure objects")) {
                if model.mode == .allTools || model.mode == .read { BackToAllToolsButton() }
            }
            Divider().padding(.horizontal, Metrics.rowInset)
            ScrollView {
                if let tab = model.activeTab {
                    MeasurePanelBody(tab: tab, state: ReviewToolsStore.shared.measureState(tab))
                } else {
                    Text("Open a PDF to measure it.")
                        .font(Typography.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Metrics.rowInset)
                }
            }
        }
    }
}

struct MeasurePanelBody: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: DocumentTab
    @Bindable var state: MeasureState
    @FocusState private var ratioFocused: Bool

    private var display: String { MeasureDisplayUnit.label }

    private var activeTool: MeasureTool? {
        if case .measure(let name) = model.quickTool { return MeasureTool(rawValue: name) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolPicker
            VStack(alignment: .leading, spacing: 2) {
                Text("Click vertices. Enter or double-click finishes a perimeter or area. Click the first point to close an area.")
                Text("Shift constrains to 45 degrees. Backspace removes a vertex. Escape cancels.")
            }
            .font(Typography.secondary)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            information
            Divider()
            snapping
            Divider()
            drawingScale
            Divider()
            saved
        }
        .controlSize(.small)
        .padding(.horizontal, Metrics.rowInset)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .onAppear { seed(); refreshListing() }
        .onChange(of: tab.currentPage) { _, _ in seed() }
        .onChange(of: tab.revision) { _, _ in refreshListing() }
        .onChange(of: state.drawingPoints) { _, _ in fieldsEdited() }
        .onChange(of: state.realDistance) { _, _ in fieldsEdited() }
        .onChange(of: state.unit) { _, _ in fieldsEdited() }
        .onChange(of: state.pageUnit) { _, _ in fieldsEdited() }
    }

    // MARK: Sections

    private var toolPicker: some View {
        Picker("Measure", selection: Binding<MeasureTool?>(get: { activeTool }, set: { if let t = $0 { choose(t) } })) {
            Text("Distance").tag(MeasureTool?.some(.distance))
            Text("Perimeter").tag(MeasureTool?.some(.perimeter))
            Text("Area").tag(MeasureTool?.some(.area))
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.regular)
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Measurement information").font(Typography.sectionHeading).foregroundStyle(.secondary)
            if let reading = state.reading {
                Text(reading.label).font(Typography.bodyEmphasis).textSelection(.enabled)
                Text("X: \(reading.deltaX.formatted(.number.precision(.fractionLength(3))))   Y: \(reading.deltaY.formatted(.number.precision(.fractionLength(3))))").font(Typography.secondary).monospacedDigit()
                Text("\(String(localized: "Angle")): \(reading.angle.formatted(.number.precision(.fractionLength(2))))°").font(Typography.secondary).monospacedDigit()
                if let scale = state.scale { Text(scale.ratio).font(Typography.secondary).foregroundStyle(.secondary) }
            } else {
                Text("Click the first point to begin.").font(Typography.body).foregroundStyle(.secondary)
            }
            LabeledContent("Label") {
                TextField("Label", text: Binding(get: { state.label }, set: { state.label = String($0.prefix(128)) }))
                    .textFieldStyle(.soft)
                    .labelsHidden()
            }
        }
    }

    private var snapping: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Snap to drawing", isOn: $state.snapEnabled)
            if state.snapEnabled {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Toggle("Endpoints", isOn: $state.snaps.endpoints)
                        Toggle("Midpoints", isOn: $state.snaps.midpoints)
                    }
                    GridRow {
                        Toggle("Intersections", isOn: $state.snaps.intersections)
                        Toggle("Paths", isOn: $state.snaps.paths)
                    }
                }
                .padding(.leading, 18)
                HStack(spacing: 8) {
                    SliderField(title: String(localized: "Sensitivity"), value: $state.sensitivity, range: 1...20, step: 1)
                    Text("Sensitivity")
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    private var drawingScale: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Drawing scale").lineLimit(1).fixedSize().help("Applying a scale switches units to m / mm.")
                TextField("1:100", text: $state.ratioText)
                    .textFieldStyle(.soft)
                    .frame(minWidth: 52, maxWidth: 70)
                    .focused($ratioFocused)
                    .accessibilityLabel("Scale")
                    .onChange(of: state.ratioText) { _, new in
                        if ratioFocused { state.ratioDirty = true }
                        if new.count > 16 { state.ratioText = String(new.prefix(16)) }
                    }
                    .onSubmit { commitRatio() }
                    .onChange(of: ratioFocused) { _, focused in if !focused { commitRatio() } }
                Menu("Common scales") {
                    ForEach(MeasureMath.ratios, id: \.self) { n in
                        Toggle(MeasureMath.formatRatio(n), isOn: Binding(get: { state.ratioText == MeasureMath.formatRatio(n) }, set: { _ in chose(n) }))
                    }
                }
                .fixedSize()
            }
            HStack(spacing: 6) {
                TextField("Page distance", value: $state.drawingPoints, format: .number.precision(.fractionLength(0...6)))
                    .textFieldStyle(.soft)
                    .frame(width: 70)
                    .accessibilityLabel("Page distance")
                Picker("Page unit", selection: Binding(get: { MeasureMath.pageUnit(picked: state.pageUnit, unit: state.unit, display: display) }, set: { state.pageUnit = $0 })) {
                    ForEach(MeasureMath.pageUnits, id: \.self) { Text(MeasureMath.label($0)).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Text("=")
                TextField("Real distance", value: $state.realDistance, format: .number.precision(.fractionLength(0...6)))
                    .textFieldStyle(.soft)
                    .frame(width: 80)
                    .accessibilityLabel("Real distance")
            }
            HStack(spacing: 6) {
                Text("Unit")
                TextField("Unit", text: Binding(get: { state.unit }, set: { state.unit = String($0.prefix(12)) }))
                    .textFieldStyle(.soft)
                    .labelsHidden()
                    .frame(width: 64)
                Stepper(value: $state.precision, in: 0...6) {
                    Text("\(String(localized: "Decimals")) \(state.precision)").monospacedDigit()
                }
            }
            Button("Calibrate from two points") { choose(.calibrate) }
            Toggle("Entire page", isOn: $state.wholePage).toggleStyle(.checkbox)
            if !state.wholePage {
                Text("Viewport rectangle in page points (x, y, width, height)").font(Typography.secondary).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 4) {
                    GridRow {
                        rectField("X", 0)
                        rectField("Y", 1)
                    }
                    GridRow {
                        rectField("Width", 2)
                        rectField("Height", 3)
                    }
                }
            }
            HStack(spacing: 6) {
                Text("Viewport")
                TextField("Viewport", text: Binding(get: { state.name }, set: { state.name = String($0.prefix(128)) }))
                    .textFieldStyle(.soft)
                    .labelsHidden()
            }
            Button("Apply scale") { apply() }
                .disabled(!allowsAnnotation)
            if let error = state.error {
                Text(error).font(Typography.secondary).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func rectField(_ title: LocalizedStringKey, _ i: Int) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, value: Binding(get: { state.rect[i] }, set: { state.rect[i] = max(0, min($0, 1e9)) }), format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.soft)
                .labelsHidden()
                .frame(width: 64)
        }
    }

    @ViewBuilder private var saved: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let listing = state.listing {
                Text("\(String(localized: "Saved measurements")): \(listing.measurements.count)").font(Typography.body)
                if !listing.unsupported.isEmpty {
                    Label("\(String(localized: "Unsupported measurements")): \(listing.unsupported.count)", icon: "exclamationmark.triangle")
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.warning)
                        .help(listing.unsupported.map { "\(String(localized: "Page")) \($0.page + 1): \($0.reason)" }.joined(separator: "\n"))
                }
                if !listing.measurements.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(listing.measurements.enumerated()), id: \.offset) { _, m in
                                Button { select(m) } label: {
                                    Text("\(String(localized: "Page")) \(m.page + 1): \(m.reading.label) \(m.label)")
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 6)
                                        .frame(height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(MeasureRowStyle())
                                .help("\(String(localized: "Page")) \(m.page + 1): \(m.reading.label) \(m.label)")
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            } else if let error = state.listingError {
                Text(error).font(Typography.secondary).foregroundStyle(Palette.danger)
            }
            Button("Export measurements as CSV") { MeasureActions.exportCSV(model) }
        }
    }

    // MARK: Actions

    private var allowsAnnotation: Bool { (try? model.engine.measureAllowed(document: tab.id)) ?? false }

    private func choose(_ tool: MeasureTool) {
        state.cancel()
        state.tool = tool
        model.quickTool = .measure(tool.rawValue)
    }

    private func seed() {
        let page = tab.currentPage
        guard state.seededPage != page else { return }
        state.seededPage = page
        if let seed = try? model.engine.measureSeed(document: tab.id, page: UInt32(page), perPoint: MeasureDisplayUnit.perPoint, unit: MeasureDisplayUnit.label, displayUnit: display) {
            state.drawingPoints = 1
            state.realDistance = seed.realDistance
            state.unit = seed.unit
            state.pageUnit = nil
            state.precision = Int(seed.precision)
        }
        MeasureMath.syncRatioText(state, display: display)
    }

    private func refreshListing() {
        guard state.listingRevision != tab.revision || state.listing == nil else { return }
        state.listingRevision = tab.revision
        do {
            state.listing = try model.engine.measurements(document: tab.id)
            state.listingError = nil
        } catch {
            state.listing = nil
            state.listingError = error.reviewMessage
        }
    }

    /// A hand edit of the fields leaves the 1:N field showing the old ratio: say the new one.
    private func fieldsEdited() {
        guard !ratioFocused else { return }
        MeasureMath.syncRatioText(state, display: display)
    }

    private func commitRatio() {
        guard state.ratioDirty else { return }
        state.ratioDirty = false
        if let n = MeasureMath.parseRatio(state.ratioText) {
            chose(n)
        } else {
            state.error = String(localized: "Enter a scale such as 1:50.")
        }
    }

    /// "1:N" typed or picked: fill the fields and apply at once.
    private func chose(_ n: Double) {
        if MeasureMath.setRatio(state, n) { state.error = nil }
        apply()
    }

    private func apply() {
        guard allowsAnnotation else { return }
        let page = tab.currentPage
        let unit = MeasureMath.pageUnit(picked: state.pageUnit, unit: state.unit, display: display)
        let r = state.rect
        let request = MeasureScaleRequest(
            page: UInt32(page), drawing: state.drawingPoints, pageUnit: unit, realDistance: state.realDistance, unit: state.unit,
            precision: UInt8(clamping: state.precision), wholePage: state.wholePage,
            rect: DisplayRect(x: r[0], y: r[1], width: r[2], height: r[3]), name: state.name)
        do {
            let summary = try model.engine.measureSetScale(document: tab.id, request: request)
            tab.update(summary)
            model.refreshCommands()
        } catch {
            state.error = error.reviewMessage
        }
    }

    private func select(_ m: MeasurementInfo) {
        tab.go(to: Int(m.page))
        state.reading = m.reading
        state.scale = m.scale
        model.quickTool = .select
    }
}

private struct MeasureRowStyle: ButtonStyle {
    @State private var isHovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(configuration.isPressed ? Palette.selectionFill : (isHovered ? Palette.hover.opacity(0.7) : .clear)))
            .trackingHover($isHovered)
    }
}

/// Measure commands that don't need the panel's view.
@MainActor
enum MeasureActions {
    static func command(_ model: AppModel, _ id: String) {
        model.leftPanel = .tool("measure")
        model.leftOpen = true
        model.allToolsExpanded = false
        if let tab = model.activeTab, let tool = MeasureTool(rawValue: String(id.dropFirst("measure.".count))) {
            let state = ReviewToolsStore.shared.measureState(tab)
            state.cancel()
            state.tool = tool
            model.quickTool = .measure(tool.rawValue)
        }
        if id == "measure.export" { exportCSV(model) }
    }

    static func exportCSV(_ model: AppModel) {
        guard let tab = model.activeTab else { return }
        do {
            let result = try model.engine.measurementsCsv(document: tab.id)
            if result.unsupported > 0 {
                model.toast(String(localized: "\(result.unsupported) measurements use an unsupported format and are left out."))
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "measurements.csv"
            panel.allowedContentTypes = [.commaSeparatedText]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try Data(result.csv.utf8).write(to: url, options: .atomic)
            model.toast(String(localized: "Saved measurements."))
        } catch {
            model.toast(error.reviewMessage)
        }
    }
}
