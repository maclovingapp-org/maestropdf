import SwiftUI

/// Enhance camera image on a page (upstream `tools/camera_ui.rs`): four corner handles dragged
/// onto a photographed document's edges, the outside dimmed; the floating bar enhances the page,
/// then offers its look, clean-up level, rotation, Crop pages, Organize pages and Done.
struct CameraOverlay: View {
    @Environment(AppModel.self) private var model
    let context: PageContext
    @State private var grab: Int?

    var body: some View {
        let state = CP.state
        if model.quickTool == .enhanceCamera, model.activeTab?.id == context.tab.id {
            if state.cameraPage == context.page {
                if state.cameraDone == nil { quad(state) }
            } else if state.cameraDone == nil {
                // A press on another page moves the quadrilateral there.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { CameraTool.place(on: context.page, model: model) }
                    .accessibilityHidden(true)
            }
        }
    }

    private func points(_ state: ConvertProtectState) -> [CGPoint] {
        let c = state.cameraCorners
        guard c.count == 8 else { return [] }
        return stride(from: 0, to: 8, by: 2).map { context.overlayPoint(CGPoint(x: CGFloat(c[$0]), y: CGFloat(c[$0 + 1]))) }
    }

    @ViewBuilder private func quad(_ state: ConvertProtectState) -> some View {
        let pts = points(state)
        let size = context.overlaySize
        if pts.count == 4 {
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: size))
                    p.addLines(pts)
                    p.closeSubpath()
                }
                .fill(Palette.scrim(0.35), style: FillStyle(eoFill: true))
                Path { p in
                    p.addLines(pts)
                    p.closeSubpath()
                }
                .stroke(Palette.marker, lineWidth: 2)
                ForEach(0..<4, id: \.self) { i in
                    Circle()
                        .fill(.white)
                        .overlay(Circle().strokeBorder(Palette.marker, lineWidth: 1.5))
                        .frame(width: 12, height: 12)
                        .position(pts[i])
                        .accessibilityLabel(Text(["Top-left corner", "Top-right corner", "Bottom-right corner", "Bottom-left corner"][i]))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        if grab == nil {
                            grab = pts.indices.min { hypot(pts[$0].x - value.startLocation.x, pts[$0].y - value.startLocation.y) < hypot(pts[$1].x - value.startLocation.x, pts[$1].y - value.startLocation.y) }
                                .flatMap { hypot(pts[$0].x - value.startLocation.x, pts[$0].y - value.startLocation.y) <= 12 ? $0 : nil }
                            if grab == nil { grab = -1 }
                        }
                        guard let g = grab, g >= 0, context.scale > 0 else { return }
                        let v = context.viewSpacePoint(CGPoint(x: min(max(value.location.x, 0), size.width), y: min(max(value.location.y, 0), size.height)))
                        CP.state.cameraCorners[g * 2] = Float(v.x)
                        CP.state.cameraCorners[g * 2 + 1] = Float(v.y)
                    }
                    .onEnded { _ in grab = nil }
            )
        }
    }
}

/// Places the camera bar at the top right of the document area, clear of a centred page's
/// corners (upstream `camera_ui::bar`: pivot right-top, 18 pt in, 12 pt down). Clicks elsewhere
/// pass through.
struct CameraBarOverlay: View {
    @Environment(AppModel.self) private var model
    let tab: DocumentTab

    var body: some View {
        if model.quickTool == .enhanceCamera, model.activeTab?.id == tab.id, CP.state.cameraPage != nil {
            VStack {
                HStack {
                    Spacer(minLength: 0)
                    CameraBar()
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
            .padding(.trailing, 18)
        }
    }
}

/// The camera tool's floating bar.
struct CameraBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var state = CP.state
        let allowed = model.isEnabled("ocr.enhance_camera")
        HStack(spacing: 8) {
            if let done = state.cameraDone {
                Picker("Look", selection: Binding(get: { CP.state.cameraLook }, set: { look in
                    CP.state.cameraLook = look
                    CameraTool.relevel(model: model)
                })) {
                    Text("Original").tag(CameraLook.original)
                    Text("Colour").tag(CameraLook.colour)
                    Text("Greyscale").tag(CameraLook.greyscale)
                    Text("Black and white").tag(CameraLook.blackWhite)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!allowed)
                Divider().frame(height: 20)
                Text("Clean-up")
                Slider(value: $state.cameraLevel, in: 0...100, step: 1) { editing in
                    if !editing { CameraTool.relevel(model: model) }
                }
                .frame(width: 120)
                .disabled(!allowed || state.cameraLook == .original)
                .accessibilityLabel("Clean-up")
                Divider().frame(height: 20)
                IconButton(Symbols.name(for: "rotate-ccw"), help: "Rotate counterclockwise", size: 26) { CameraTool.rotate(model: model, clockwise: false) }
                    .disabled(!allowed)
                IconButton(Symbols.name(for: "rotate-cw"), help: "Rotate clockwise", size: 26) { CameraTool.rotate(model: model, clockwise: true) }
                    .disabled(!allowed)
                PillButton(title: String(localized: "Crop pages")) { CameraTool.leave(model: model, then: "page.crop") }
                PillButton(title: String(localized: "Organize pages")) { CameraTool.leave(model: model, then: "page.organize") }
                PillButton(title: String(localized: "Done"), isPrimary: true) { CameraTool.leave(model: model) }
                let _ = done
            } else {
                PillButton(title: String(localized: "Enhance page"), isPrimary: true) { CameraTool.enhance(model: model) }
                    .disabled(!allowed || state.cameraCorners.count != 8)
                PillButton(title: String(localized: "Cancel")) { CameraTool.leave(model: model) }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floating(in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .fixedSize()
    }
}

@MainActor
enum CameraTool {
    /// `ocr.enhance_camera`: corners on the document's edges when they can be found, else inset.
    static func begin(model: AppModel) {
        guard let tab = model.activeTab else { return }
        model.quickTool = .enhanceCamera
        CP.state.cameraDone = nil
        place(on: tab.currentPage, model: model)
        model.toast(String(localized: "Drag the corners onto the document’s edges, then choose Enhance page."))
    }

    static func place(on page: Int, model: AppModel) {
        guard let tab = model.activeTab else { return }
        CP.state.cameraPage = page
        CP.state.cameraCorners = (try? model.engine.cameraCorners(document: tab.id, page: UInt32(page))) ?? []
    }

    static func enhance(model: AppModel) {
        guard let tab = model.activeTab, let page = CP.state.cameraPage else { return }
        do {
            let r = try model.engine.cameraEnhance(document: tab.id, page: UInt32(page), corners: CP.state.cameraCorners)
            CP.update(model, document: tab.id, r.summary)
            CP.state.cameraDone = r.state
            CP.state.cameraLook = r.state.appliedLook
            CP.state.cameraLevel = Double(r.state.appliedLevel)
        } catch {
            model.toast(String(localized: "Enhance camera image failed: \(error.bridgeMessage)"))
        }
    }

    static func relevel(model: AppModel) {
        guard let tab = model.activeTab, let done = CP.state.cameraDone else { return }
        let look = CP.state.cameraLook
        let level = UInt8(CP.state.cameraLevel)
        guard look != done.appliedLook || level != done.appliedLevel else { return }
        do {
            let r = try model.engine.cameraRelevel(document: tab.id, state: done, look: look, level: level)
            CP.update(model, document: tab.id, r.summary)
            CP.state.cameraDone = r.state
            CP.state.cameraLook = r.state.appliedLook
            CP.state.cameraLevel = Double(r.state.appliedLevel)
        } catch {
            CP.state.cameraLook = done.appliedLook
            CP.state.cameraLevel = Double(done.appliedLevel)
            model.toast(error.bridgeMessage)
        }
    }

    static func rotate(model: AppModel, clockwise: Bool) {
        guard let tab = model.activeTab, let done = CP.state.cameraDone else { return }
        do {
            let r = try model.engine.cameraRotate(document: tab.id, state: done, clockwise: clockwise)
            CP.update(model, document: tab.id, r.summary)
            CP.state.cameraDone = r.state
        } catch {
            model.toast(error.bridgeMessage)
        }
    }

    static func leave(model: AppModel, then command: String? = nil) {
        CP.state.cameraPage = nil
        CP.state.cameraCorners = []
        CP.state.cameraDone = nil
        if model.quickTool == .enhanceCamera { model.quickTool = .select }
        if let command { model.run(command) }
    }
}
