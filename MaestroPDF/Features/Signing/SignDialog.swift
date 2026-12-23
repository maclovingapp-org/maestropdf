import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Sign with a Digital ID, Configure a Digital ID for Signing, and Sign / Certify as
/// (upstream `sign_ui/dialog.rs`).
struct SignDialog: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var state = SigningState.shared

    var body: some View {
        Group {
            switch state.signDraft?.step {
            case .choose: ChooseIDStep(close: close)
            case .configure: ConfigureIDStep(close: close)
            case .signAs: SignAsStep(close: close)
            case nil: EmptyView()
            }
        }
    }

    private func close() {
        state.signDraft = nil
        dismiss()
    }
}

private struct ErrorLine: View {
    let error: String?
    var body: some View {
        if let error, !error.isEmpty {
            Text(error).font(Typography.body).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Choose

struct ChooseIDStep: View {
    @State private var state = SigningState.shared
    let close: () -> Void

    var body: some View {
        let d = state.signDraft
        let ids = state.digitalIDs
        DialogScaffold(symbol: Symbols.name(for: "signature"), title: String(localized: "Sign with a digital ID"),
                       subtitle: String(localized: "Choose the digital ID to sign this document with."), width: 560) {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(ids.enumerated()), id: \.offset) { i, e in
                            IDRow(entry: e, isSelected: d?.selected == i, osStore: state.isOSKeyStore(e))
                                .onTapGesture(count: 2) {
                                    guard e.unusable == nil else { return }
                                    state.signDraft?.selected = i
                                    state.signDraft?.step = .signAs
                                }
                                .onTapGesture {
                                    guard e.unusable == nil else { return }
                                    state.signDraft?.selected = i
                                    state.signDraft?.confirmRemove = nil
                                }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction {
                                    guard e.unusable == nil else { return }
                                    state.signDraft?.selected = i
                                    state.signDraft?.confirmRemove = nil
                                }
                        }
                        if ids.isEmpty {
                            Text("No digital IDs yet.").font(Typography.body).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                        }
                    }
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: ids.count < 4)
                if let i = d?.confirmRemove, ids.indices.contains(i) {
                    Text("Remove “\(ids[i].name)” from this list? The file itself is not deleted.")
                        .font(Typography.body)
                        .padding(.top, 6)
                    HStack {
                        Button("Remove", role: .destructive) { state.removeDigitalID(at: i) }
                        Button("Cancel") { state.signDraft?.confirmRemove = nil }
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            // Plain buttons: while the remove confirmation shows, its own Cancel takes Esc.
            Button("Configure New Digital ID") {
                state.signDraft?.step = .configure
                state.signDraft?.error = nil
            }
            if d?.confirmRemove == nil {
                Button("Remove") { state.signDraft?.confirmRemove = removable }
                    .disabled(removable == nil)
            }
            Spacer(minLength: 0)
            Button("Cancel", role: .cancel) { close() }
                .keyboardShortcut(d?.confirmRemove == nil ? .cancelAction : nil)
            Button("Continue") {
                state.signDraft?.step = .signAs
                state.signDraft?.error = nil
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.pillPrimary)
            .disabled(d?.selected == nil)
        }
    }

    private var removable: Int? {
        guard let s = state.signDraft?.selected, state.digitalIDs.indices.contains(s), !state.isOSKeyStore(state.digitalIDs[s]) else { return nil }
        return s
    }
}

private struct IDRow: View {
    let entry: DigitalIdEntry
    let isSelected: Bool
    let osStore: Bool
    @State private var isHovered = false

    var body: some View {
        let usable = entry.unusable == nil
        HStack(spacing: 10) {
            Image(icon: Symbols.name(for: "badge-check"))
                .font(.system(size: 18))
                .foregroundStyle(usable ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(Typography.bodyEmphasis).foregroundStyle(usable ? .primary : .secondary)
                    .lineLimit(1).truncationMode(.middle)
                Text(detail).font(Typography.secondary).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Palette.selectionFill : (isHovered && usable ? Palette.hover : .clear))
        )
        .contentShape(Rectangle())
        .trackingHover($isHovered)
        .help("\(entry.name)\n\(detail)")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private var detail: String {
        let store = entry.path.hasPrefix("keychain:") ? String(localized: "Keychain  ·  ") : (entry.path.hasPrefix("windows:") ? String(localized: "Windows store  ·  ") : "")
        if let reason = entry.unusable { return store + reason }
        let email = entry.email.isEmpty ? "" : "\(entry.email)  ·  "
        return store + email + String(localized: "Issued by: ") + entry.issuer + String(localized: ", Expires: ") + entry.expires
    }
}

// MARK: - Configure

struct ConfigureIDStep: View {
    @Environment(AppModel.self) private var model
    @State private var state = SigningState.shared
    let close: () -> Void
    @State private var working = false

    var body: some View {
        @Bindable var state = state
        let create = state.signDraft?.newID.create ?? true
        DialogScaffold(symbol: "person.badge.key", title: String(localized: "Configure a digital ID for signing"),
                       subtitle: String(localized: "Use a digital ID from a file, or create a self-signed one."), width: 560) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: binding(\.create)) {
                    Text("Use a Digital ID from a file").tag(false)
                    Text("Create a new Digital ID (self-signed, saved to a password-protected file)").tag(true)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .padding(.bottom, 4)
                if create {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                        row(String(localized: "Name")) { TextField("", text: binding(\.name)).frame(width: 260) }
                        row(String(localized: "Organizational Unit")) { TextField("", text: binding(\.unit)).frame(width: 260) }
                        row(String(localized: "Organization Name")) { TextField("", text: binding(\.organization)).frame(width: 260) }
                        row(String(localized: "Email Address")) { TextField("", text: binding(\.email)).frame(width: 260) }
                        row(String(localized: "Country/Region")) {
                            TextField("US", text: binding(\.country)).frame(width: 60)
                                .onChange(of: state.signDraft?.newID.country ?? "") { _, v in if v.count > 2 { state.signDraft?.newID.country = String(v.prefix(2)) } }
                        }
                        row(String(localized: "Key Algorithm")) {
                            Picker("", selection: binding(\.key)) {
                                ForEach(Array(state.constants.keyAlgorithms.enumerated()), id: \.offset) { i, label in Text(label).tag(i) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        row(String(localized: "Password")) { SecureField("", text: binding(\.password)).frame(width: 200) }
                        row(String(localized: "Confirm Password")) { SecureField("", text: binding(\.confirm)).frame(width: 200) }
                    }
                    .textFieldStyle(.soft)
                    Text("Valid for 5 years, for digital signatures. Self-signed IDs are usually not trusted by others.")
                        .font(Typography.secondary).foregroundStyle(.secondary)
                } else {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                        row(String(localized: "File (.p12, .pfx)")) {
                            HStack {
                                TextField("", text: binding(\.file)).frame(width: 220)
                                Button("Browse…") { browse() }
                            }
                        }
                        row(String(localized: "Password")) { SecureField("", text: binding(\.filePassword)).frame(width: 200) }
                    }
                    .textFieldStyle(.soft)
                }
                ErrorLine(error: state.signDraft?.error).padding(.top, 4)
            }
            .padding(.horizontal, DialogMetrics.inset)
            .padding(.bottom, 16)
        } footer: {
            if !state.digitalIDs.isEmpty {
                Button("Back") {
                    state.signDraft?.step = .choose
                    state.signDraft?.error = nil
                }
            }
            Spacer(minLength: 0)
            if working { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel) { close() }
                .keyboardShortcut(.cancelAction)
            Button(create ? String(localized: "Save") : String(localized: "Continue")) { go() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.pillPrimary)
                .disabled(working)
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder control: () -> C) -> some View {
        GridRow {
            Text(label).font(Typography.body).gridColumnAlignment(.leading)
            control()
        }
    }

    private func binding<T>(_ key: WritableKeyPath<NewIDDraft, T>) -> Binding<T> {
        Binding(get: { (state.signDraft?.newID ?? NewIDDraft())[keyPath: key] }, set: { state.signDraft?.newID[keyPath: key] = $0 })
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["p12", "pfx"].compactMap { UTType(filenameExtension: $0) }
        panel.message = String(localized: "Digital ID")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.signDraft?.newID.file = url.path
    }

    private func go() {
        guard let n = state.signDraft?.newID else { return }
        let folder = state.idFolder.path
        working = true
        Task {
            // Key generation takes a moment (RSA 4096 several seconds); off the main thread.
            let result = await Task.detached { () -> Result<DigitalIdEntry, Error> in
                do {
                    if n.create {
                        return .success(try SigningEngine.makeID(n, folder: folder))
                    }
                    return .success(try SigningEngine.importID(n))
                } catch { return .failure(error) }
            }.value
            working = false
            switch result {
            case .success(let entry):
                let i = state.addDigitalID(entry)
                state.signDraft?.selected = i
                state.signDraft?.step = .choose
                state.signDraft?.error = nil
                state.signDraft?.newID = NewIDDraft()
            case .failure(let error):
                state.signDraft?.error = error.localizedDescription
            }
        }
    }
}

extension SigningEngine {
    nonisolated static func makeID(_ n: NewIDDraft, folder: String) throws -> DigitalIdEntry {
        try Engine().digitalIdCreate(name: n.name, unit: n.unit, organization: n.organization, email: n.email, country: n.country, key: UInt32(max(n.key, 0)), password: n.password, confirm: n.confirm, dir: folder)
    }

    nonisolated static func importID(_ n: NewIDDraft) throws -> DigitalIdEntry {
        try Engine().digitalIdImport(path: n.file, password: n.filePassword)
    }
}

// MARK: - Sign as

struct SignAsStep: View {
    @Environment(AppModel.self) private var model
    @State private var state = SigningState.shared
    let close: () -> Void
    @State private var date = ""

    var body: some View {
        @Bindable var state = state
        if let d = state.signDraft, let i = d.selected, state.digitalIDs.indices.contains(i) {
            let entry = state.digitalIDs[i]
            let verb = d.certify != nil ? String(localized: "Certify") : String(localized: "Sign")
            let visible = d.rect != nil || d.field != nil
            DialogScaffold(symbol: Symbols.name(for: "signature"), title: String(localized: "\(verb) as “\(entry.name)”"),
                           subtitle: String(localized: "Review the signature details before you sign."), width: 560) {
                VStack(alignment: .leading, spacing: 8) {
                    if visible {
                        Text("Appearance").font(Typography.sectionHeading).foregroundStyle(.secondary)
                        AppearancePreview(name: entry.name, lines: lines(name: entry.name), graphic: graphic, showName: d.showName)
                        HStack(spacing: 14) {
                            Toggle("Name", isOn: draft(\.showName))
                            Toggle("Date", isOn: draft(\.showDate))
                            Toggle("Reason", isOn: draft(\.showReason))
                            Toggle("Location", isOn: draft(\.showLocation))
                            Toggle("Distinguished name", isOn: draft(\.showDistinguishedName))
                            Toggle("Labels", isOn: draft(\.showLabels))
                        }
                        .toggleStyle(.checkbox)
                        HStack(spacing: 12) {
                            Text("Graphic")
                            Picker("Graphic", selection: draft(\.graphic)) {
                                Text("Signer’s name").tag(SignGraphicChoice.name)
                                Text("Fill & Sign signature").tag(SignGraphicChoice.fillSign).selectionDisabled(state.signature == nil)
                                Text("Image").tag(SignGraphicChoice.image).selectionDisabled(d.image == nil)
                            }
                            .pickerStyle(.radioGroup)
                            .horizontalRadioGroupLayout()
                            .labelsHidden()
                            .fixedSize()
                            Button("Choose image…") { chooseImage() }
                        }
                        .padding(.bottom, 4)
                    } else {
                        Text("The signature will be invisible.").font(Typography.body).foregroundStyle(.secondary)
                    }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                        if d.certify != nil {
                            GridRow {
                                Text("Permitted actions after certifying")
                                Picker("", selection: Binding(get: { state.signDraft?.certify ?? 2 }, set: { state.signDraft?.certify = $0 })) {
                                    Text("No changes allowed").tag(UInt8(1))
                                    Text("Form fill-in and digital signatures").tag(UInt8(2))
                                    Text("Annotations, form fill-in, and digital signatures").tag(UInt8(3))
                                }
                                .labelsHidden()
                                .frame(width: 300)
                            }
                        }
                        GridRow {
                            Text("Reason")
                            TextField(String(localized: "Optional"), text: draft(\.reason)).frame(width: 260)
                        }
                        GridRow {
                            Text("Location")
                            TextField(String(localized: "Optional"), text: draft(\.location)).frame(width: 260)
                        }
                        GridRow {
                            if state.isOSKeyStore(entry) {
                                Text("")
                                Text("The key is in the macOS Keychain, which may ask to allow Maestro PDF to use it.")
                                    .font(Typography.secondary).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Digital ID password")
                                SecureField("", text: draft(\.password)).frame(width: 200)
                                    .onSubmit { sign() }
                            }
                        }
                    }
                    .textFieldStyle(.soft)
                    ErrorLine(error: d.error).padding(.top, 4)
                }
                .padding(.horizontal, DialogMetrics.inset)
                .padding(.bottom, 16)
            } footer: {
                Button("Back") {
                    state.signDraft?.step = .choose
                    state.signDraft?.error = nil
                }
                DialogButtons(primaryTitle: String(localized: "Sign"), cancel: { close() }, primary: { sign() })
            }
            .onAppear { date = (try? model.engine.signatureSigningDate()) ?? "" }
        } else {
            Color.clear.frame(height: 1).onAppear { state.signDraft?.step = .choose }
        }
    }

    private func draft<T>(_ key: WritableKeyPath<SignDraft, T>) -> Binding<T> {
        Binding(get: { state.signDraft.map { $0[keyPath: key] } ?? SignDraft(tab: 0, page: 0, step: .choose)[keyPath: key] }, set: { state.signDraft?[keyPath: key] = $0 })
    }

    private var graphic: SavedSignature? {
        guard let d = state.signDraft else { return nil }
        switch d.graphic {
        case .name: return nil
        case .fillSign: return state.signature
        case .image: return d.image.map { .image(png: $0.png, width: Int($0.width), height: Int($0.height)) }
        }
    }

    private func lines(name: String) -> [String] {
        guard let d = state.signDraft else { return [] }
        return model.engine.signPreviewLines(request: SigningCommands.request(from: d, entry: nil, graphic: nil), name: name, date: date)
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = String(localized: "Image")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let image = try SigningEngine.shared.fillImportSignatureImage(bytes: try Data(contentsOf: url))
            state.signDraft?.image = image
            state.signDraft?.graphic = .image
            state.signDraft?.error = nil
        } catch {
            model.toast(error.localizedDescription)
        }
    }

    private func sign() {
        if SigningCommands.finishSigning(model: model) { close() }
    }
}

/// The signature as it will look: the graphic (or the name) on the left, the details beside it.
struct AppearancePreview: View {
    let name: String
    let lines: [String]
    let graphic: SavedSignature?
    let showName: Bool

    var body: some View {
        let alone = graphic != nil && lines.isEmpty
        HStack(spacing: 12) {
            if let graphic {
                SavedSignatureView(saved: graphic)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showName {
                Text(name).font(.system(size: 22)).foregroundStyle(Color.black).lineLimit(2).minimumScaleFactor(0.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !alone {
                Text(lines.joined(separator: "\n")).font(.system(size: 11)).foregroundStyle(Color(white: 0.13))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .frame(height: 96)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.separator))
    }
}
