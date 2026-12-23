import AppKit
import Foundation
import Observation

/// A saved signature or initials (upstream `SavedSig`): drawn strokes (normalised to the pad's
/// width, y up), typed text drawn in the script font, or an imported image (PNG).
enum SavedSignature: Codable, Equatable, Sendable {
    case drawn([[CGPoint]])
    case typed(String)
    case image(png: Data, width: Int, height: Int)

    /// Flat `x0, y0, x1, y1, …` per stroke, as the bridge takes them.
    var flatStrokes: [[Float]] {
        guard case .drawn(let strokes) = self else { return [] }
        return strokes.map { $0.flatMap { [Float($0.x), Float($0.y)] } }
    }

    var text: String {
        if case .typed(let t) = self { return t }
        return ""
    }

    var png: Data? {
        if case .image(let png, _, _) = self { return png }
        return nil
    }
}

/// The eight Fill & Sign tools (upstream `FillTool`), in `FILL_TOOLS` order.
enum FillTool: String, CaseIterable, Identifiable, Sendable {
    case text, cross, check, dot, line, date, signature, initials

    var id: String { rawValue }
    var command: String { "sign.fill.\(rawValue)" }

    init?(command: String) {
        guard command.hasPrefix("sign.fill.") else { return nil }
        self.init(rawValue: String(command.dropFirst("sign.fill.".count)))
    }

    var label: String {
        switch self {
        case .text: String(localized: "Add text")
        case .check: String(localized: "Checkmark")
        case .cross: String(localized: "Cross")
        case .dot: String(localized: "Dot")
        case .line: String(localized: "Line")
        case .date: String(localized: "Date")
        case .signature: String(localized: "Sign")
        case .initials: String(localized: "Initials")
        }
    }

    var icon: String {
        switch self {
        case .text: "type"
        case .check: "check"
        case .cross: "x"
        case .dot: "circle-dot"
        case .line: "minus"
        case .date: "clock-3"
        case .signature, .initials: "signature"
        }
    }

    var isMark: Bool { [.check, .cross, .dot, .line].contains(self) }
}

/// Text being typed onto a page (upstream `TypeBox`).
struct FillTypeBox: Equatable {
    let tab: UInt64
    let page: Int
    /// The click, in the page's view space (points, y down).
    let click: CGPoint
    /// The box's top-left corner, in view space.
    let origin: CGPoint
    var text = ""
    let look: FillTextLook
}

/// A tab showing the bytes a signature covers (upstream `Snapshot` of kind `SignedVersion`).
struct SignedSnapshot: Equatable {
    /// The name of the document it was opened from.
    let from: String
    /// The 1-based revision shown.
    let revision: UInt32
    let signedLen: UInt64

    var message: String {
        String(localized: "You are viewing the signed version of “\(from)” (revision \(revision)). It is a snapshot: changes here won't affect the original.")
    }
}

/// The signing dialogs' steps (upstream `SignStep`).
enum SignStep: Equatable { case choose, configure, signAs }

/// What a visible signature shows on its left (upstream `SignGraphic`).
enum SignGraphicChoice: Equatable, Codable {
    case name, fillSign, image
}

/// The signing dialogs' state (upstream `SignDraft`).
struct SignDraft {
    var tab: UInt64
    var page: Int
    /// The signature rectangle, view space `[x0, y0, x1, y1]`; `nil`: invisible.
    var rect: [Double]?
    var field: String?
    /// Certify with these permissions (1–3); `nil` signs.
    var certify: UInt8?
    var step: SignStep
    var selected: Int?
    var password = ""
    var reason = ""
    var location = ""
    var showName = true
    var showDate = true
    var showReason = false
    var showLocation = false
    var showDistinguishedName = false
    var showLabels = true
    var graphic: SignGraphicChoice = .name
    var image: SignatureImageData?
    var newID = NewIDDraft()
    var error: String?
    var confirmRemove: Int?
}

struct NewIDDraft {
    var create = true
    var name = ""
    var unit = ""
    var organization = ""
    var email = ""
    var country = ""
    var key = 0
    var password = ""
    var confirm = ""
    var file = ""
    var filePassword = ""
}

/// The signature pad's state (upstream `SigDraft`).
struct SignatureDraft {
    enum Mode: String, CaseIterable, Identifiable { case type, draw, image, scan; var id: String { rawValue } }
    var initials = false
    var editing = false
    var mode: Mode = .type
    var strokes: [[CGPoint]] = []
    var text = ""
    /// The Image tab's result.
    var image: SignatureImageData?
    /// The Scan tab's photo and result.
    var scan: SignatureScan?
    var frame: ScanFrame?
    var sensitivity: Double = 50
    var scanned: SignatureImageData?
    var scanProblem: String?
    var scanning = false
    var photoVersion = 0

    init(initials: Bool, name: String) {
        self.initials = initials
        text = initials ? String(name.split(whereSeparator: \.isWhitespace).compactMap(\.first)) : name.trimmingCharacters(in: .whitespaces)
    }

    init(initials: Bool, saved: SavedSignature) {
        self.initials = initials
        editing = true
        switch saved {
        case .drawn(let s): strokes = s; mode = .draw
        case .typed(let t): text = t
        case .image(let png, let w, let h): image = SignatureImageData(png: png, width: UInt32(w), height: UInt32(h)); mode = .image
        }
    }

    var what: String { initials ? String(localized: "initials") : String(localized: "signature") }

    /// Take back the last drawn stroke (and any empty ones a bare click left).
    @discardableResult
    mutating func undoStroke() -> Bool {
        while let s = strokes.popLast() {
            if s.count > 1 { return true }
        }
        return false
    }

    func ready(maxChars: Int) -> Bool {
        switch mode {
        case .scan: return scanned != nil && !scanning
        case .image: return image != nil
        case .draw: return strokes.contains { $0.count > 1 }
        case .type:
            let t = text.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && t.count <= maxChars
        }
    }

    var saved: SavedSignature? {
        switch mode {
        case .scan: return scanned.map { .image(png: $0.png, width: Int($0.width), height: Int($0.height)) }
        case .image: return image.map { .image(png: $0.png, width: Int($0.width), height: Int($0.height)) }
        case .draw: return .drawn(strokes)
        case .type: return .typed(text.trimmingCharacters(in: .whitespaces))
        }
    }
}

/// Fill & Sign and signing state shared by the panels, hotbar, overlays and dialogs. Saved
/// signatures, digital IDs, trusted certificates and the text look persist across launches.
@MainActor
@Observable
final class SigningState {
    static let shared = SigningState()

    // Saved signature and initials
    var signature: SavedSignature? { didSet { persist(signature, "signing.signature") } }
    var initials: SavedSignature? { didSet { persist(initials, "signing.initials") } }

    // Fill tool
    /// The tool the hotbar shows when no fill tool is active.
    var lastTool: FillTool = .text
    var textSize: Double = 10 { didSet { AppModel.storage.set(textSize, forKey: "signing.textSize") } }
    var textColor: [Double] = [0, 0, 0] { didSet { AppModel.storage.set(textColor, forKey: "signing.textColor") } }
    var borderWidth: Double = 0
    var borderColor: [Double]?
    var borderShape = "rectangle"
    var typeBox: FillTypeBox?
    /// A signature rectangle being dragged: (tab, page, start, current) in view space.
    var signDrag: (tab: UInt64, page: Int, start: CGPoint, end: CGPoint)?
    /// The pointer over a page while placing an image signature (tab, page, view point).
    var hover: (tab: UInt64, page: Int, point: CGPoint)?

    // Dialogs
    var signatureDraft = SignatureDraft(initials: false, name: "")
    var signDraft: SignDraft?
    var certChain: [CertificateInfo] = []
    /// Signatures panel entries shown open, by field name.
    var expandedSignatures: Set<String> = []

    // Digital IDs
    /// File IDs (persisted) followed by the Keychain's (listed again at each signing).
    var digitalIDs: [DigitalIdEntry] = []
    var signGraphic: SignGraphicChoice = .name { didSet { persist(signGraphic, "signing.graphic") } }
    var signGraphicImage: SignatureImageData?
    var trustRestored = false

    /// Tabs showing a signed version (View signed version), by tab id.
    var snapshots: [UInt64: SignedSnapshot] = [:]

    /// A tab closed: drop what was kept for it.
    func forget(_ id: UInt64) {
        snapshots[id] = nil
        if typeBox?.tab == id { typeBox = nil }
        if signDrag?.tab == id { signDrag = nil }
        if hover?.tab == id { hover = nil }
    }

    /// Undo, redo or revert ran on `tab` (`r.onHistoryStep`). A signature rectangle being dragged
    /// held page geometry from before the step, so it goes. Text being typed stays open, as
    /// the upstream app's type box does (it isn't in the document yet, so nothing it names was
    /// renumbered), unless its page went with the step. The selected Fill & Sign text is a
    /// comment selection, which the Comments area's own hook clears.
    func historyStepped(_ tab: DocumentTab) {
        if signDrag?.tab == tab.id { signDrag = nil }
        if let box = typeBox, box.tab == tab.id, box.page >= tab.pageCount { typeBox = nil }
    }

    @ObservationIgnored let constants: FillConstants

    private init() {
        constants = Engine().fillConstants()
        let d = AppModel.storage
        signature = Self.load("signing.signature")
        initials = Self.load("signing.initials")
        if let s = d.object(forKey: "signing.textSize") as? Double { textSize = s }
        if let c = d.array(forKey: "signing.textColor") as? [Double], c.count == 3 { textColor = c }
        signGraphic = Self.load("signing.graphic") ?? .name
        let files: [StoredID] = Self.load("signing.digitalIDs") ?? []
        digitalIDs = files.map(\.entry)
    }

    var look: FillTextLook {
        FillTextLook(size: textSize, red: textColor[0], green: textColor[1], blue: textColor[2], borderWidth: borderWidth, borderColor: borderWidth > 0 ? borderColor : nil, borderShape: borderWidth > 0 ? borderShape : "rectangle")
    }

    func saved(initials: Bool) -> SavedSignature? { initials ? self.initials : signature }

    /// The comment author: the name signatures and initials start from.
    var author: String {
        let stored = AppModel.storage.string(forKey: "author")?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? NSFullUserName() : stored
    }

    // MARK: Digital IDs

    func isOSKeyStore(_ e: DigitalIdEntry) -> Bool { e.path.hasPrefix("keychain:") || e.path.hasPrefix("windows:") }

    /// Add a digital ID file to the list (or replace it if it's there). Returns its index.
    @discardableResult
    func addDigitalID(_ entry: DigitalIdEntry) -> Int {
        if let i = digitalIDs.firstIndex(where: { $0.path == entry.path }) {
            digitalIDs[i] = entry
            persistIDs()
            return i
        }
        let firstOS = digitalIDs.firstIndex(where: isOSKeyStore) ?? digitalIDs.count
        digitalIDs.insert(entry, at: firstOS)
        persistIDs()
        return firstOS
    }

    /// Take a digital ID file off the list (the file stays on disk). Keychain IDs can't be removed.
    @discardableResult
    func removeDigitalID(at index: Int) -> Bool {
        guard digitalIDs.indices.contains(index), !isOSKeyStore(digitalIDs[index]) else { return false }
        digitalIDs.remove(at: index)
        persistIDs()
        if var d = signDraft {
            d.confirmRemove = nil
            switch d.selected {
            case .some(let s) where s > index: d.selected = s - 1
            case .some(let s) where s == index: d.selected = digitalIDs.firstIndex { $0.unusable == nil }
            default: break
            }
            if digitalIDs.isEmpty { d.step = .configure }
            signDraft = d
        }
        return true
    }

    /// List the Keychain's signing identities after the file IDs.
    func refreshKeychain(engine: Engine) -> String? {
        digitalIDs.removeAll(where: isOSKeyStore)
        do {
            digitalIDs.append(contentsOf: try engine.digitalIdKeychain())
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Where new digital IDs are saved.
    var idFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("Maestro PDF", isDirectory: true).appendingPathComponent("Digital IDs", isDirectory: true)
    }

    // MARK: Trust

    /// The trusted certificates persist as DER; the engine starts without them.
    func restoreTrust(engine: Engine) {
        guard !trustRestored else { return }
        trustRestored = true
        let ders = AppModel.storage.array(forKey: "signing.trusted") as? [Data] ?? []
        guard !ders.isEmpty else { return }
        try? engine.signatureSetTrustedCertificates(ders: ders)
    }

    func persistTrust(engine: Engine) {
        let ders = ((try? engine.signatureTrustedCertificates()) ?? []).map(\.der)
        AppModel.storage.set(ders, forKey: "signing.trusted")
    }

    // MARK: Persistence

    private struct StoredID: Codable {
        var path, name, issuer, email, expires: String
        var entry: DigitalIdEntry { DigitalIdEntry(path: path, name: name, issuer: issuer, email: email, expires: expires, unusable: nil) }
    }

    private func persistIDs() {
        let files = digitalIDs.filter { !isOSKeyStore($0) }.map { StoredID(path: $0.path, name: $0.name, issuer: $0.issuer, email: $0.email, expires: $0.expires) }
        persist(files, "signing.digitalIDs")
    }

    private func persist<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            AppModel.storage.set(data, forKey: key)
        } else {
            AppModel.storage.removeObject(forKey: key)
        }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = AppModel.storage.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

extension QuickTool {
    var fillTool: FillTool? {
        if case .fill(let id) = self { return FillTool(rawValue: id) }
        return nil
    }
}
