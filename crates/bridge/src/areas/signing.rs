//! Fill & Sign and digital signatures (upstream `tools/fill_sign.rs`, `tools/sign_ui.rs`).
//!
//! Points cross the boundary in a page's *view space*: points from the page's top-left corner,
//! y down, after its `/Rotate` (what `PageContext` draws in, divided by its scale). The engine
//! turns them into user space here, so the app never needs the page's crop box or rotation.
//!
//! Every method is prefixed `fill_`, `signature_`, `sign_` or `digital_id_`, so they never clash
//! with another area's methods on [`Engine`].

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use pdfcraft_engine::sign::{self, Appearance, AppearanceLabels, Certificate, DigitalId, Name, PrivateKey};
use pdfcraft_engine::signature_scan::{DEFAULT_SENSITIVITY, PREVIEW_MAX_SIDE, SCAN_MAX_SIDE};
use pdfcraft_engine::{
    BorderShape, Edit, FillMark, NewAnnotation, PhotoRect, ScanError, Shape, SignOptions, SignatureImage, SignatureInfo, SignaturePhoto,
    SignatureStatus, Style, Turn, annot_text, displayed_offset, script_outline, text_box_at, typed_signature_graphic, typed_signature_shape,
};
use pdfcraft_render::PageInfo;

use crate::{BridgeError, DocumentSummary, Engine, doc};

/// The default size of Fill & Sign text (upstream `TEXT_SIZE`), and its range.
pub const FILL_TEXT_SIZE: f64 = 10.0;
pub const FILL_MIN_TEXT_SIZE: f64 = 4.0;
pub const FILL_MAX_TEXT_SIZE: f64 = 300.0;
/// The borders the toolbar offers around typed text (points; 0: none), and the largest allowed.
pub const FILL_TEXT_BORDERS: [f64; 6] = [0.0, 0.5, 1.0, 1.5, 2.0, 3.0];
pub const FILL_MAX_TEXT_BORDER: f64 = 12.0;

/// The key algorithms of a new digital ID, in the order the dialog lists them.
const KEY_ALGORITHMS: [(&str, &str); 4] =
    [("2048-bit RSA", "rsa2048"), ("3072-bit RSA", "rsa3072"), ("4096-bit RSA", "rsa4096"), ("256-bit ECDSA (P-256)", "p256")];

fn edit_error(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn io_error(e: impl std::fmt::Display) -> BridgeError {
    BridgeError::Io { message: e.to_string() }
}

// MARK: - Records

/// Fill & Sign constants the app's controls use.
#[derive(Clone, Debug, uniffi::Record)]
pub struct FillConstants {
    pub text_size: f64,
    pub min_text_size: f64,
    pub max_text_size: f64,
    pub text_borders: Vec<f64>,
    pub max_signature_chars: u32,
    pub default_sensitivity: u8,
    pub key_algorithms: Vec<String>,
    pub min_password_chars: u32,
}

/// How typed text and dates look: size, colour and the border around them.
#[derive(Clone, Debug, uniffi::Record)]
pub struct FillTextLook {
    pub size: f64,
    /// Text colour, 0–1 per channel.
    pub red: f64,
    pub green: f64,
    pub blue: f64,
    /// Border width in points (0: none).
    pub border_width: f64,
    /// The border's own colour (`None`: the text's).
    pub border_color: Option<Vec<f64>>,
    /// "rectangle", "oval" or "circle".
    pub border_shape: String,
}

/// A typed signature's outlines in the script font (y up), for previews.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ScriptOutlineInfo {
    /// Each contour as flat pairs `x0, y0, x1, y1, …`.
    pub contours: Vec<Vec<f64>>,
    pub left: f64,
    pub bottom: f64,
    pub right: f64,
    pub top: f64,
}

/// An imported or scanned signature image (PNG, near-white paper made transparent).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SignatureImageData {
    pub png: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

/// A frame on a signature photo, in photo pixels.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct ScanFrame {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl From<PhotoRect> for ScanFrame {
    fn from(r: PhotoRect) -> Self {
        Self { x: r.x, y: r.y, width: r.width, height: r.height }
    }
}

impl From<ScanFrame> for PhotoRect {
    fn from(r: ScanFrame) -> Self {
        PhotoRect { x: r.x, y: r.y, width: r.width, height: r.height }
    }
}

/// A photo's pixels for display (straight RGBA, rows from the top).
#[derive(Clone, Debug, uniffi::Record)]
pub struct ScanThumbnail {
    pub rgba: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

/// A digital ID the app lists (the file stays where it is; Keychain IDs are `keychain:` references).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct DigitalIdEntry {
    pub path: String,
    pub name: String,
    pub issuer: String,
    pub email: String,
    pub expires: String,
    /// Why the ID can't sign, shown greyed (never selectable).
    pub unusable: Option<String>,
}

/// A certificate, with everything the Signatures panel and Certificate Viewer show.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CertificateInfo {
    /// The whole DER encoding (to trust or export it).
    pub der: Vec<u8>,
    pub display_name: String,
    pub subject: String,
    pub issuer: String,
    pub issuer_common_name: Option<String>,
    pub organization: Option<String>,
    pub email: Option<String>,
    pub not_before: String,
    pub not_after: String,
    /// Key usage bits (bit 0 digitalSignature … bit 8 decipherOnly), if present.
    pub key_usage: Option<u16>,
    pub serial_hex: String,
    pub public_key: String,
    pub is_ca: bool,
    pub self_signed: bool,
    pub sha1: String,
    pub sha256: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SignatureVerdict {
    Valid,
    Unknown,
    Invalid,
}

impl From<SignatureStatus> for SignatureVerdict {
    fn from(s: SignatureStatus) -> Self {
        match s {
            SignatureStatus::Valid => Self::Valid,
            SignatureStatus::Unknown => Self::Unknown,
            SignatureStatus::Invalid => Self::Invalid,
        }
    }
}

/// One signature field of a document (Signatures panel).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SignatureRecord {
    pub field: String,
    pub signed: bool,
    /// 0-based page of its widget.
    pub page: Option<u32>,
    pub signer: Option<String>,
    pub certify: Option<u8>,
    /// 1-based revision the signature covers.
    pub revision: u32,
    /// Length of the signed revision (View signed version).
    pub signed_len: u64,
    pub status: SignatureVerdict,
    /// Sentences explaining the verdict (English).
    pub details: Vec<String>,
    pub reason: Option<String>,
    pub location: Option<String>,
    /// The signing time as the panel shows it.
    pub date: Option<String>,
    pub algorithm: Option<String>,
    pub certificate: Option<CertificateInfo>,
    /// The signer's chain for the Certificate Viewer: the signer first, then its issuers.
    pub chain: Vec<CertificateInfo>,
    /// Its widget on the page, in view space `[x0, y0, x1, y1]`, when it is visible there.
    pub widget: Option<Vec<f64>>,
    /// The one-line verdict (the page badge's tooltip).
    pub summary: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SignatureBannerKind {
    Certified,
    Invalid,
    Valid,
    Problems,
}

/// The message bar of a signed document (upstream `sign_ui::banner`).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SignatureBanner {
    pub kind: SignatureBannerKind,
    /// The bar's sentence, ready to show.
    pub message: String,
}

/// Everything a signing needs (Sign with a Digital ID ▸ Sign as).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SignRequest {
    /// The digital ID: a `.p12`/`.pfx` path or a `keychain:` reference.
    pub id_path: String,
    pub password: String,
    pub page: u32,
    /// The signature rectangle in the page's view space `[x0, y0, x1, y1]`; `None`: invisible.
    pub rect: Option<Vec<f64>>,
    /// Sign this empty signature field instead.
    pub field: Option<String>,
    /// Certify with these permissions (1 no changes, 2 form fill and signing, 3 also comments).
    pub certify: Option<u8>,
    pub reason: String,
    pub location: String,
    pub show_name: bool,
    pub show_date: bool,
    pub show_reason: bool,
    pub show_location: bool,
    pub show_distinguished_name: bool,
    pub show_labels: bool,
    /// The graphic on the left: "name", "strokes", "typed" or "image".
    pub graphic: String,
    /// Drawn strokes (flat pairs, y up, the pad 1 wide), the typed text, or the image (PNG/JPEG).
    pub graphic_strokes: Vec<Vec<f32>>,
    pub graphic_text: String,
    pub graphic_image: Option<Vec<u8>>,
}

// MARK: - Helpers

fn shape_named(s: &str) -> BorderShape {
    BorderShape::parse(s).unwrap_or_default()
}

fn rgb(v: &[f64]) -> Option<[f64; 3]> {
    match v {
        [r, g, b] if [r, g, b].iter().all(|c| c.is_finite() && (0.0..=1.0).contains(*c)) => Some([*r, *g, *b]),
        _ => None,
    }
}

/// Two colours alike to the precision a PDF stores them with.
fn same_colour(a: &[f64], b: &[f64]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| (x - y).abs() < 0.002)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(" ")
}

fn pairs(flat: &[f32]) -> Vec<[f32; 2]> {
    flat.as_chunks::<2>().0.iter().filter(|p| p[0].is_finite() && p[1].is_finite()).copied().collect()
}

fn certificate_info(c: &Certificate) -> CertificateInfo {
    CertificateInfo {
        der: c.raw.clone(),
        display_name: c.display_name(),
        subject: c.subject.display(),
        issuer: c.issuer.display(),
        issuer_common_name: c.issuer.common_name().map(str::to_string),
        organization: c.subject.organization().map(str::to_string),
        email: c.subject.email().map(str::to_string),
        not_before: c.not_before.to_string(),
        not_after: c.not_after.to_string(),
        key_usage: c.key_usage,
        serial_hex: c.serial_hex(),
        public_key: c.public_key.describe(),
        is_ca: c.is_ca,
        self_signed: c.is_self_signed(),
        sha1: hex(&sign::keys::DigestAlg::Sha1.digest(&[&c.raw])),
        sha256: hex(&sign::keys::DigestAlg::Sha256.digest(&[&c.raw])),
    }
}

/// The list entry of a digital ID (upstream `entry_for`).
fn entry_for(path: &str, c: &Certificate) -> DigitalIdEntry {
    DigitalIdEntry {
        path: path.to_string(),
        name: c.display_name(),
        issuer: c.issuer.common_name().map(str::to_string).unwrap_or_else(|| c.issuer.display()),
        email: c.subject.email().unwrap_or("").to_string(),
        expires: format!("{:04}.{:02}.{:02}", c.not_after.year, c.not_after.month, c.not_after.day),
        unusable: None,
    }
}

fn record_of(s: &SignatureInfo, pages: &[PageInfo]) -> SignatureRecord {
    let widget = match (s.visible, s.page.and_then(|p| pages.get(p)), s.rect) {
        (true, Some(info), Some(r)) if r.iter().all(|v| v.is_finite() && v.abs() < f64::from(f32::MAX)) => {
            let a = info.user_to_view(r[0] as f32, r[1] as f32);
            let b = info.user_to_view(r[2] as f32, r[3] as f32);
            Some(vec![f64::from(a[0].min(b[0])), f64::from(a[1].min(b[1])), f64::from(a[0].max(b[0])), f64::from(a[1].max(b[1]))])
        }
        _ => None,
    };
    let chain = s.certificate.as_ref().map_or_else(Vec::new, |c| {
        let mut chain = vec![certificate_info(c)];
        chain.extend(s.chain.iter().filter(|x| x.raw != c.raw).map(certificate_info));
        chain
    });
    SignatureRecord {
        field: s.field.clone(),
        signed: s.signed,
        page: s.page.and_then(|p| u32::try_from(p).ok()),
        signer: s.signer.clone(),
        certify: s.certify,
        revision: u32::try_from(s.revision).unwrap_or(u32::MAX),
        signed_len: u64::try_from(s.signed_len).unwrap_or(u64::MAX),
        status: s.status.into(),
        details: s.details.iter().map(|d| d.message.clone()).collect(),
        reason: s.reason.clone(),
        location: s.location.clone(),
        date: s.date.as_deref().map(sign::pdf::display_date),
        algorithm: s.algorithm.clone(),
        certificate: s.certificate.as_ref().map(certificate_info),
        chain,
        widget,
        summary: s.summary().to_string(),
    }
}

/// The message bar for signed documents: a valid certification heads it only when every
/// signature is valid, otherwise a signature's problem comes first.
fn banner_of(sigs: &[SignatureInfo]) -> Option<SignatureBanner> {
    let signed: Vec<&SignatureInfo> = sigs.iter().filter(|s| s.signed).collect();
    if signed.is_empty() {
        return None;
    }
    if let Some(c) = signed.iter().find(|s| s.certify.is_some())
        && signed.iter().all(|s| s.status == SignatureStatus::Valid)
    {
        let by = c
            .certificate
            .as_ref()
            .map(|x| {
                let org = x.subject.organization().map(|o| format!(", {o}")).unwrap_or_default();
                let who = format!("{}{org}", x.display_name());
                match x.issuer.common_name() {
                    Some(issuer) => format!("{who}, certificate issued by {issuer}."),
                    None => format!("{who}, certificate issued by an unknown issuer."),
                }
            })
            .unwrap_or_default();
        return Some(SignatureBanner { kind: SignatureBannerKind::Certified, message: format!("Certified by {by}").trim_end().to_string() });
    }
    Some(if signed.iter().any(|s| s.status == SignatureStatus::Invalid) {
        SignatureBanner { kind: SignatureBannerKind::Invalid, message: "At least one signature is invalid.".into() }
    } else if signed.iter().all(|s| s.status == SignatureStatus::Valid) {
        SignatureBanner { kind: SignatureBannerKind::Valid, message: "Signed and all signatures are valid.".into() }
    } else {
        SignatureBanner { kind: SignatureBannerKind::Problems, message: "At least one signature has problems.".into() }
    })
}

/// The detail lines of a visible signature as signing stamps them (the distinguished name aside).
fn detail_lines(a: &Appearance, labels: &AppearanceLabels, name: &str, reason: &str, location: &str, date: &str) -> Vec<String> {
    let label = |l: &str, v: &str| if a.labels { format!("{l}{v}") } else { v.to_string() };
    let mut lines = Vec::new();
    if a.name {
        if a.labels {
            lines.push(labels.signed_by.clone());
        }
        lines.push(name.to_string());
    }
    if a.reason && !reason.trim().is_empty() {
        lines.push(label(&labels.reason, reason.trim()));
    }
    if a.location && !location.trim().is_empty() {
        lines.push(label(&labels.location, location.trim()));
    }
    if a.date {
        lines.push(label(&labels.date, date));
    }
    lines.retain(|l| !l.is_empty());
    lines
}

fn appearance_of(r: &SignRequest) -> Appearance {
    Appearance {
        name: r.show_name,
        date: r.show_date,
        reason: r.show_reason,
        location: r.show_location,
        distinguished_name: r.show_distinguished_name,
        labels: r.show_labels,
    }
}

/// A typewriter box sized to its text (upstream `comments::text_box_rect`; `min_width` 0 for the
/// box a circle goes around).
fn text_box_rect(at: [f64; 2], text: &str, size: f64, rotation: i64, min_width: f64) -> [f64; 4] {
    let pad = 2.0;
    let longest = text.lines().map(|l| annot_text::text_width(l, size)).fold(0.0, f64::max);
    let w = (longest + 2.0 * pad + 4.0).clamp(min_width, 300.0);
    let lines = annot_text::wrap(text, size, w - 2.0 * pad).len().max(1);
    let h = lines as f64 * size * 1.2 + 2.0 * pad + 2.0;
    text_box_at(rotation, at, w, h).unwrap_or([at[0], at[1] - h, at[0] + w, at[1]])
}

fn valid_size(size: f64) -> f64 {
    if size.is_finite() && (FILL_MIN_TEXT_SIZE..=FILL_MAX_TEXT_SIZE).contains(&size) { size } else { FILL_TEXT_SIZE }
}

/// Typed text in `look`, its displayed top-left at `at` (upstream `typed_with`).
fn typed_with(page: usize, at: [f64; 2], text: &str, rotation: i64, author: &str, look: &FillTextLook) -> Edit {
    let size = valid_size(look.size);
    let width = if look.border_width.is_finite() && (0.0..=FILL_MAX_TEXT_BORDER).contains(&look.border_width) { look.border_width } else { 0.0 };
    let shape_kind = shape_named(&look.border_shape);
    let [x0, y0, x1, y1] = text_box_rect(at, text, size, rotation, if width > 0.0 && shape_kind == BorderShape::Circle { 0.0 } else { 40.0 });
    let shape = Shape::Typewriter { rect: [x0 - width, y0 - width, x1 + width, y1 + width], font_size: size };
    let style = Style {
        color: rgb(&[look.red, look.green, look.blue]).unwrap_or([0.0; 3]),
        width,
        border_color: look.border_color.as_deref().and_then(rgb).filter(|_| width > 0.0),
        border_shape: if width > 0.0 { shape_kind } else { BorderShape::Rectangle },
        ..Style::default_for(&shape)
    };
    Edit::AddAnnotation(NewAnnotation { page, shape, style, contents: text.to_string(), author: author.to_string() })
}

fn new_annotation(page: usize, shape: Shape, author: &str) -> Edit {
    let style = Style::default_for(&shape);
    Edit::AddAnnotation(NewAnnotation { page, shape, style, contents: String::new(), author: author.to_string() })
}

/// Drawn strokes (normalised, y up) placed with their left edge at `at`, 150 pt wide, upright as
/// displayed on a page turned by `rotation` (upstream `signature_at`).
fn signature_at(page: usize, at: [f64; 2], strokes: &[Vec<[f32; 2]>], rotation: i64, author: &str) -> Option<Edit> {
    let w = 150.0;
    let (min_y, max_y) = strokes.iter().flatten().fold((f32::MAX, f32::MIN), |(a, b), p| (a.min(p[1]), b.max(p[1])));
    if !(min_y.is_finite() && max_y.is_finite()) || min_y > max_y {
        return None;
    }
    let h = f64::from(max_y - min_y).max(0.05) * w;
    let strokes: Vec<Vec<[f64; 2]>> = strokes
        .iter()
        .filter(|s| !s.is_empty())
        .map(|s| {
            s.iter()
                .map(|p| {
                    let (dx, dy) = (f64::from(p[0]) * w, f64::from(p[1] - min_y) * w - h / 2.0);
                    displayed_offset(rotation, at, dx, dy)
                })
                .collect()
        })
        .collect();
    (!strokes.is_empty()).then(|| new_annotation(page, Shape::Signature { strokes }, author))
}

/// A saved signature (strokes, typed text or image) placed at `at` (upstream `fill_sign::place`).
#[allow(clippy::too_many_arguments)]
fn place(page: usize, info: &PageInfo, at: [f64; 2], strokes: &[Vec<[f32; 2]>], text: &str, image: Option<&[u8]>, initials: bool, author: &str) -> Result<Option<Edit>, BridgeError> {
    let rotation = i64::from(info.rotation);
    if let Some(bytes) = image {
        let image = SignatureImage::from_bytes(bytes).map_err(|e| edit_error(e.to_string()))?;
        return Ok(image.edit(page, info, at, initials, author));
    }
    if strokes.iter().any(|s| !s.is_empty()) {
        return Ok(signature_at(page, at, strokes, rotation, author));
    }
    let [left, bottom, right, top] = script_outline(text).bounds();
    let height = if initials { 24.0_f64 } else { 32.0_f64 };
    // Long names stay within the placement width of drawn signatures.
    let height = height.min(150.0 * (top - bottom).max(0.1) / (right - left).max(0.01));
    Ok(typed_signature_shape(at, text, height, rotation).map(|shape| new_annotation(page, shape, author)))
}

/// A graphic for a visible digital signature from the request's choice.
fn graphic_of(r: &SignRequest) -> Result<Option<sign::Graphic>, BridgeError> {
    match r.graphic.as_str() {
        "strokes" => {
            let strokes: Vec<Vec<[f64; 2]>> = r
                .graphic_strokes
                .iter()
                .map(|s| pairs(s).into_iter().map(|p| [f64::from(p[0]), f64::from(p[1])]).collect::<Vec<_>>())
                .filter(|s| !s.is_empty())
                .collect();
            if strokes.is_empty() { Err(edit_error("The saved signature has nothing to draw.")) } else { Ok(Some(sign::Graphic::Strokes(strokes))) }
        }
        "typed" => typed_signature_graphic(&r.graphic_text).map(Some).ok_or_else(|| edit_error("The saved signature has nothing to draw.")),
        "image" => {
            let bytes = r.graphic_image.as_deref().ok_or_else(|| edit_error("Choose an image for the signature."))?;
            let image = SignatureImage::from_bytes(bytes).map_err(|e| edit_error(e.to_string()))?;
            Ok(Some(image.graphic()))
        }
        _ => Ok(None),
    }
}

/// Open a digital ID by its list path: a `keychain:` reference, or a PKCS #12 file and password.
fn open_id(path: &str, password: &str) -> Result<DigitalId, BridgeError> {
    if path.starts_with("keychain:") {
        #[cfg(target_os = "macos")]
        return sign::keychain::find(path).map_err(|e| edit_error(e.to_string()));
        #[cfg(not(target_os = "macos"))]
        return Err(edit_error(format!("{path}: Keychain identities are only available on macOS")));
    }
    let bytes = std::fs::read(path).map_err(|e| io_error(format!("{path}: {e}")))?;
    sign::pkcs12::open(&bytes, password).map_err(|e| match e {
        sign::SignError::WrongPassword => edit_error("The password is incorrect."),
        e => edit_error(e.to_string()),
    })
}

/// Save a new digital ID as `<stem>.p12`, or `<stem> 2.p12`, … when the name is taken. The file
/// is always created fresh (never written through a file or link already there) and only its
/// owner can read it: it holds the private key.
fn save_new_id_file(dir: &Path, stem: &str, p12: &[u8]) -> std::io::Result<PathBuf> {
    use std::io::ErrorKind;
    for i in 1..=10_000u32 {
        let path = dir.join(if i == 1 { format!("{stem}.p12") } else { format!("{stem} {i}.p12") });
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
        let file = match opts.open(&path) {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::AlreadyExists => continue,
            Err(e) if e.kind() == ErrorKind::PermissionDenied && path.symlink_metadata().is_ok() => continue,
            Err(e) => return Err(e),
        };
        let written = {
            let mut file = file;
            file.write_all(p12).and_then(|()| file.sync_all())
        };
        if let Err(e) = written {
            let _ = std::fs::remove_file(&path);
            return Err(e);
        }
        return Ok(path);
    }
    Err(std::io::Error::new(ErrorKind::AlreadyExists, "no free file name for the digital ID"))
}

/// Write `bytes` to `path` through a temporary file in the same folder, then rename it over.
fn write_atomically(path: &str, bytes: &[u8]) -> std::io::Result<()> {
    let target = Path::new(path);
    let dir = target.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or_else(|| Path::new("."));
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "signed.pdf".into());
    let temp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
    let result = std::fs::File::create(&temp).and_then(|mut f| f.write_all(bytes).and_then(|()| f.sync_all())).and_then(|()| std::fs::rename(&temp, target));
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}

impl Engine {
    /// A page's info and a view-space point turned into user space.
    fn page_point(&self, document: u64, page: u32, x: f64, y: f64) -> Result<(PageInfo, [f64; 2]), BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = d.info.pages.get(page as usize).cloned().ok_or_else(|| edit_error("That page doesn't exist."))?;
        if !(x.is_finite() && y.is_finite()) {
            return Err(edit_error("That point is not on the page."));
        }
        let u = info.view_to_user(x as f32, y as f32);
        Ok((info, [f64::from(u[0]), f64::from(u[1])]))
    }

    fn apply_signing_edit(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }

    fn date_text(&self) -> Result<String, BridgeError> {
        let session = self.lock()?;
        let lang = session.date_language().unwrap_or("en").to_string();
        session.today_text_for_pdf(None, Some(&lang)).map_err(edit_error)
    }
}

#[uniffi::export]
impl Engine {
    // MARK: Fill & Sign

    pub fn fill_constants(&self) -> FillConstants {
        FillConstants {
            text_size: FILL_TEXT_SIZE,
            min_text_size: FILL_MIN_TEXT_SIZE,
            max_text_size: FILL_MAX_TEXT_SIZE,
            text_borders: FILL_TEXT_BORDERS.to_vec(),
            max_signature_chars: u32::try_from(pdfcraft_engine::MAX_SIGNATURE_CHARS).unwrap_or(u32::MAX),
            default_sensitivity: DEFAULT_SENSITIVITY,
            key_algorithms: KEY_ALGORITHMS.iter().map(|k| k.0.to_string()).collect(),
            min_password_chars: u32::try_from(sign::pkcs12::MIN_PASSWORD_CHARS).unwrap_or(8),
        }
    }

    /// Black 10 pt text without a border.
    pub fn fill_default_look(&self) -> FillTextLook {
        FillTextLook { size: FILL_TEXT_SIZE, red: 0.0, green: 0.0, blue: 0.0, border_width: 0.0, border_color: None, border_shape: "rectangle".into() }
    }

    /// Where the text box opened by a click at (`x`, `y`) has its top-left corner, in view space:
    /// typed text starts a little above the click, as displayed.
    pub fn fill_text_origin(&self, document: u64, page: u32, x: f64, y: f64, size: f64) -> Result<Vec<f64>, BridgeError> {
        let (info, at) = self.page_point(document, page, x, y)?;
        let top = displayed_offset(i64::from(info.rotation), at, 0.0, valid_size(size) * 0.6);
        let v = info.user_to_view(top[0] as f32, top[1] as f32);
        Ok(vec![f64::from(v[0]), f64::from(v[1])])
    }

    /// Fill & Sign ▸ Add text, committed from the box opened by a click at (`x`, `y`).
    #[allow(clippy::too_many_arguments)]
    pub fn fill_add_text(&self, document: u64, page: u32, x: f64, y: f64, text: String, look: FillTextLook, author: String) -> Result<DocumentSummary, BridgeError> {
        if text.trim().is_empty() {
            return self.summary_of(document);
        }
        let (info, at) = self.page_point(document, page, x, y)?;
        let rotation = i64::from(info.rotation);
        let top = displayed_offset(rotation, at, 0.0, valid_size(look.size) * 0.6);
        self.apply_signing_edit(document, typed_with(page as usize, top, &text, rotation, &author, &look))
    }

    /// The look of Fill & Sign text `(page, index)`, when it is typed Fill & Sign text the
    /// toolbar may restyle (upstream `selected_fill_text`): not locked, in a document that allows
    /// comments. `None` for anything else.
    pub fn fill_text_look_of(&self, document: u64, page: u32, index: u32) -> Result<Option<FillTextLook>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let (page, index) = (page as usize, index as usize);
        let typed = d.info.annotations.iter().any(|a| a.page == page && a.index == index && a.fill_sign && a.subtype == "FreeText" && !a.locked);
        if !(typed && d.allows_annotation()) {
            return Ok(None);
        }
        let Some(p) = d.comment_props(page, index) else { return Ok(None) };
        let [red, green, blue] = p.color.unwrap_or([0.0; 3]);
        let width = p.width.unwrap_or(0.0);
        Ok(Some(FillTextLook {
            size: p.font_size.unwrap_or(FILL_TEXT_SIZE),
            red,
            green,
            blue,
            border_width: width,
            border_color: p.border_color.map(|c| c.to_vec()),
            border_shape: p.border_shape.unwrap_or_default().name().to_lowercase(),
        }))
    }

    /// Restyle Fill & Sign text `(page, index)` to `look`: only what differs from its current
    /// look changes, as one undo step (the upstream app's hotbar text controls on the selected text).
    /// Border ▸ None also takes an oval's or circle's shape.
    pub fn fill_restyle_text(&self, document: u64, page: u32, index: u32, look: FillTextLook) -> Result<DocumentSummary, BridgeError> {
        let Some(was) = self.fill_text_look_of(document, page, index)? else {
            return Err(edit_error("That text can't be restyled."));
        };
        let (pg, ix) = (page as usize, index as usize);
        let mut edits = Vec::new();
        let color = rgb(&[look.red, look.green, look.blue]).ok_or_else(|| edit_error("That colour isn't valid."))?;
        if !same_colour(&color, &[was.red, was.green, was.blue]) {
            edits.push(Edit::StyleAnnotation { page: pg, index: ix, color: Some(color), opacity: None, width: None, endings: None });
        }
        if format!("{:.3}", look.size) != format!("{:.3}", was.size) {
            edits.push(Edit::FontSizeAnnotation { page: pg, index: ix, size: valid_size(look.size) });
        }
        let width = if look.border_width.is_finite() && (0.0..=FILL_MAX_TEXT_BORDER).contains(&look.border_width) { look.border_width } else { 0.0 };
        if (width - was.border_width).abs() > f64::EPSILON {
            edits.push(Edit::StyleAnnotation { page: pg, index: ix, color: None, opacity: None, width: Some(width), endings: None });
        }
        let border_color = look.border_color.as_deref().and_then(rgb);
        let border_changed = match (&border_color, &was.border_color) {
            (Some(a), Some(b)) => !same_colour(a, b),
            (None, None) => false,
            _ => true,
        };
        if border_changed {
            edits.push(Edit::BorderColorAnnotation { page: pg, index: ix, color: border_color });
        }
        let shape = if width > 0.0 { shape_named(&look.border_shape) } else { BorderShape::Rectangle };
        if shape != shape_named(&was.border_shape) {
            edits.push(Edit::BorderShapeAnnotation { page: pg, index: ix, shape });
        }
        match edits.len() {
            0 => self.summary_of(document),
            1 => self.apply_signing_edit(document, edits.remove(0)),
            _ => self.apply_signing_edit(document, Edit::Batch { label: "Change comment properties".into(), edits }),
        }
    }

    /// The newest annotation on `page` (the highest `/Annots` position that isn't a reply): what
    /// a signature or initials just placed there is, to select it for adjustment.
    pub fn fill_newest_annotation(&self, document: u64, page: u32) -> Result<Option<u32>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let page = page as usize;
        Ok(d.info.annotations.iter().filter(|a| a.page == page && !a.is_reply()).map(|a| a.index).max().and_then(|i| u32::try_from(i).ok()))
    }

    /// Today in the session's date format, or why it can't be written into the PDF yet.
    pub fn fill_today_text(&self) -> Result<String, BridgeError> {
        self.date_text()
    }

    /// Fill & Sign ▸ Date: today's date placed where the click was.
    pub fn fill_add_date(&self, document: u64, page: u32, x: f64, y: f64, look: FillTextLook, author: String) -> Result<DocumentSummary, BridgeError> {
        let text = self.date_text()?;
        self.fill_add_text(document, page, x, y, text, look, author)
    }

    /// Fill & Sign ▸ Checkmark, Cross, Dot or Line (`mark`: "check", "cross", "dot", "line"),
    /// centred on the click.
    pub fn fill_add_mark(&self, document: u64, page: u32, x: f64, y: f64, mark: String, author: String) -> Result<DocumentSummary, BridgeError> {
        let mark = match mark.as_str() {
            "check" => FillMark::Check,
            "cross" => FillMark::Cross,
            "dot" => FillMark::Dot,
            "line" => FillMark::Line,
            other => return Err(edit_error(format!("unknown mark {other}"))),
        };
        let (info, at) = self.page_point(document, page, x, y)?;
        let rect = mark.rect_at(at, i64::from(info.rotation));
        self.apply_signing_edit(document, new_annotation(page as usize, Shape::Mark { rect, mark }, &author))
    }

    /// Place a saved signature or initials with its left edge at the click: an image (PNG or
    /// JPEG bytes) if given, else drawn strokes (flat pairs, y up, the pad 1 wide) if any, else
    /// `text` in the script font.
    #[allow(clippy::too_many_arguments)]
    pub fn fill_place_signature(
        &self,
        document: u64,
        page: u32,
        x: f64,
        y: f64,
        initials: bool,
        strokes: Vec<Vec<f32>>,
        text: String,
        image: Option<Vec<u8>>,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        let (info, at) = self.page_point(document, page, x, y)?;
        let strokes: Vec<Vec<[f32; 2]>> = strokes.iter().map(|s| pairs(s)).collect();
        let edit = place(page as usize, &info, at, &strokes, &text, image.as_deref(), initials, &author)?
            .ok_or_else(|| edit_error("The saved signature has nothing to draw."))?;
        self.apply_signing_edit(document, edit)
    }

    /// Where an image signature `width`×`height` pixels would be placed for a pointer at
    /// (`x`, `y`): its view-space rectangle `[x0, y0, x1, y1]`, for the ghost preview.
    #[allow(clippy::too_many_arguments)]
    pub fn fill_image_signature_rect(&self, document: u64, page: u32, x: f64, y: f64, width: u32, height: u32, initials: bool) -> Result<Vec<f64>, BridgeError> {
        let (info, at) = self.page_point(document, page, x, y)?;
        let (w, h) = (f64::from(width.max(1)), f64::from(height.max(1)));
        let scale = (150.0 / w).min(if initials { 24.0 } else { 32.0 } / h);
        let r = pdfcraft_engine::signature_image::upright_box(i64::from(info.rotation), at, w * scale, h * scale)
            .ok_or_else(|| edit_error("That point is not on the page."))?;
        let a = info.user_to_view(r[0] as f32, r[1] as f32);
        let b = info.user_to_view(r[2] as f32, r[3] as f32);
        Ok(vec![f64::from(a[0].min(b[0])), f64::from(a[1].min(b[1])), f64::from(a[0].max(b[0])), f64::from(a[1].max(b[1]))])
    }

    /// The text in the script font, for the signature pad's preview and saved previews.
    pub fn fill_script_outline(&self, text: String) -> ScriptOutlineInfo {
        let o = script_outline(&text);
        let [left, bottom, right, top] = o.bounds();
        ScriptOutlineInfo { contours: o.contours.iter().map(|c| c.iter().flat_map(|p| [p[0], p[1]]).collect()).collect(), left, bottom, right, top }
    }

    /// Import a PNG or JPEG as a signature image (up to 4 MiB), making near-white paper
    /// transparent.
    pub fn fill_import_signature_image(&self, bytes: Vec<u8>) -> Result<SignatureImageData, BridgeError> {
        let image = SignatureImage::from_bytes(&bytes)
            .and_then(|i| i.remove_white_background(245, 35))
            .map_err(|e| edit_error(format!("Couldn't import the signature image: {e}")))?;
        let [w, h] = image.size();
        Ok(SignatureImageData { png: image.bytes().as_ref().clone(), width: u32::try_from(w).unwrap_or(0), height: u32::try_from(h).unwrap_or(0) })
    }

    /// Fill & Sign ▸ Scan: a photo of a signature on paper.
    pub fn fill_open_signature_photo(&self, bytes: Vec<u8>) -> Result<Arc<SignatureScan>, BridgeError> {
        let photo = pdfcraft_engine::guard(|| SignaturePhoto::from_bytes(&bytes))
            .map_err(|e| edit_error(format!("Couldn't use the photo: {e}")))?
            .map_err(|e| edit_error(format!("Couldn't use the photo: {e}")))?;
        Ok(Arc::new(SignatureScan { photo: Mutex::new(photo) }))
    }

    // MARK: Digital signatures

    /// The document's signature fields, validated against the trusted certificates.
    pub fn signature_list(&self, document: u64) -> Result<Vec<SignatureRecord>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let mut list: Vec<&SignatureInfo> = d.signatures.iter().collect();
        list.sort_by_key(|s| (!s.signed, s.revision));
        Ok(list.into_iter().map(|s| record_of(s, &d.info.pages)).collect())
    }

    /// The signature message bar, if the document is signed.
    pub fn signature_banner(&self, document: u64) -> Result<Option<SignatureBanner>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(banner_of(&d.signatures))
    }

    /// The trusted certificates (DER).
    pub fn signature_trusted_certificates(&self) -> Result<Vec<CertificateInfo>, BridgeError> {
        Ok(self.lock()?.trusted_certificates().iter().map(certificate_info).collect())
    }

    /// Replace the trusted certificates and revalidate every open document (Validate all
    /// signatures passes the current list). Certificates that don't parse are skipped.
    pub fn signature_set_trusted_certificates(&self, ders: Vec<Vec<u8>>) -> Result<(), BridgeError> {
        let certs: Vec<Certificate> = ders.iter().filter_map(|d| Certificate::parse(d).ok()).collect();
        self.lock()?.set_trusted_certificates(certs);
        Ok(())
    }

    /// Add one certificate to the trusted certificates and revalidate.
    pub fn signature_trust_certificate(&self, der: Vec<u8>) -> Result<(), BridgeError> {
        let cert = Certificate::parse(&der).map_err(|e| edit_error(e.to_string()))?;
        let mut session = self.lock()?;
        let mut certs = session.trusted_certificates().to_vec();
        if !certs.iter().any(|c| c.raw == cert.raw) {
            certs.push(cert);
        }
        session.set_trusted_certificates(certs);
        Ok(())
    }

    /// The certificate as PEM text (Export certificate).
    pub fn signature_certificate_pem(&self, der: Vec<u8>) -> Result<String, BridgeError> {
        let cert = Certificate::parse(&der).map_err(|e| edit_error(e.to_string()))?;
        Ok(sign::x509::to_pem(&cert))
    }

    /// The signing time as a visible signature will show it.
    pub fn signature_signing_date(&self) -> Result<String, BridgeError> {
        Ok(sign::pdf::display_date(&self.lock()?.signing_date()))
    }

    /// Defaults for Sign as: name, date and labels shown; the signer's name as the graphic.
    pub fn sign_default_request(&self) -> SignRequest {
        let a = Appearance::default();
        SignRequest {
            id_path: String::new(),
            password: String::new(),
            page: 0,
            rect: None,
            field: None,
            certify: None,
            reason: String::new(),
            location: String::new(),
            show_name: a.name,
            show_date: a.date,
            show_reason: a.reason,
            show_location: a.location,
            show_distinguished_name: a.distinguished_name,
            show_labels: a.labels,
            graphic: "name".into(),
            graphic_strokes: Vec::new(),
            graphic_text: String::new(),
            graphic_image: None,
        }
    }

    /// The detail lines the appearance preview shows beside the name or graphic.
    pub fn sign_preview_lines(&self, request: SignRequest, name: String, date: String) -> Vec<String> {
        detail_lines(&appearance_of(&request), &AppearanceLabels::default(), &name, &request.reason, &request.location, &date)
    }

    /// Sign (or certify) the document as it is now, write the signed file to `out_path` and
    /// make it the document's file. Signing can't be undone.
    pub fn sign_document(&self, document: u64, request: SignRequest, out_path: String) -> Result<DocumentSummary, BridgeError> {
        let id = open_id(&request.id_path, &request.password)?;
        let some = |s: &str| (!s.trim().is_empty()).then(|| s.trim().to_string());
        let visible = request.rect.is_some() || request.field.is_some();
        let graphic = if visible { graphic_of(&request)? } else { None };
        let rect = match request.rect.as_deref() {
            Some([x0, y0, x1, y1]) => {
                let (info, a) = self.page_point(document, request.page, *x0, *y0)?;
                let b = info.view_to_user(*x1 as f32, *y1 as f32);
                let b = [f64::from(b[0]), f64::from(b[1])];
                Some([a[0].min(b[0]), a[1].min(b[1]), a[0].max(b[0]), a[1].max(b[1])])
            }
            Some(_) => return Err(edit_error("The signature rectangle needs four numbers.")),
            None => None,
        };
        let opts = SignOptions {
            field: request.field.clone(),
            page: request.page as usize,
            rect,
            reason: some(&request.reason),
            location: some(&request.location),
            certify: request.certify.map(|c| c.clamp(1, 3)),
            appearance: appearance_of(&request),
            appearance_labels: AppearanceLabels::default(),
            graphic,
            ..SignOptions::default()
        };
        let mut session = self.lock()?;
        let signed = session.sign(doc(document), &id, opts)?;
        write_atomically(&out_path, signed.as_slice()).map_err(|e| io_error(format!("Could not save: {e}")))?;
        session.mark_signed(doc(document), signed, Some(out_path))?;
        drop(session);
        self.summary_of(document)
    }

    /// Open the signed version of a signature (`signed_len` bytes of the file) as a new document
    /// named "<name> (signed version).pdf".
    pub fn signature_open_signed_version(&self, document: u64, signed_len: u64) -> Result<DocumentSummary, BridgeError> {
        let id = {
            let mut session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let end = usize::try_from(signed_len).unwrap_or(usize::MAX).min(d.bytes.len());
            let stem = d.name.trim_end_matches(".pdf").trim_end_matches(".PDF").to_string();
            let bytes = d.bytes.get(..end).map(<[u8]>::to_vec).unwrap_or_default();
            let password = d.password.clone();
            session
                .open(format!("{stem} (signed version).pdf"), None, Arc::new(bytes), password.as_deref())
                .map_err(|e| BridgeError::Open { message: format!("Couldn't open the signed version: {e}") })?
        };
        self.summary_of(id.0)
    }

    // MARK: Digital IDs

    /// The signing identities in the user's keychains (and smart cards), as list entries.
    pub fn digital_id_keychain(&self) -> Result<Vec<DigitalIdEntry>, BridgeError> {
        #[cfg(target_os = "macos")]
        {
            let ids = sign::keychain::identities(None).map_err(|e| edit_error(format!("The Keychain's digital IDs couldn't be listed: {e}")))?;
            Ok(ids
                .into_iter()
                .map(|id| {
                    let mut entry = entry_for(&sign::keychain::reference(&id.certificate), &id.certificate);
                    if let Some(name) = id.friendly_name {
                        entry.name = name;
                    }
                    entry
                })
                .collect())
        }
        #[cfg(not(target_os = "macos"))]
        Ok(Vec::new())
    }

    /// Configure ▸ Use a Digital ID from a file: open it with its password.
    pub fn digital_id_import(&self, path: String, password: String) -> Result<DigitalIdEntry, BridgeError> {
        let id = open_id(&path, &password)?;
        Ok(entry_for(&path, &id.certificate))
    }

    /// Configure ▸ Create a new Digital ID: a self-signed ID valid for 5 years, saved as a
    /// password-protected `.p12` in `dir` (owner-only). `key` indexes the key algorithms.
    #[allow(clippy::too_many_arguments)]
    pub fn digital_id_create(
        &self,
        name: String,
        unit: String,
        organization: String,
        email: String,
        country: String,
        key: u32,
        password: String,
        confirm: String,
        dir: String,
    ) -> Result<DigitalIdEntry, BridgeError> {
        if name.trim().is_empty() {
            return Err(edit_error("Enter a name."));
        }
        if password.chars().count() < sign::pkcs12::MIN_PASSWORD_CHARS {
            return Err(edit_error("The password must have at least 8 characters."));
        }
        if password != confirm {
            return Err(edit_error("The passwords do not match."));
        }
        let alg = KEY_ALGORITHMS.get(key as usize).map_or("rsa2048", |k| k.1);
        let private = match alg {
            "rsa3072" => PrivateKey::generate_rsa(3072),
            "rsa4096" => PrivateKey::generate_rsa(4096),
            "p256" => PrivateKey::generate_p256(),
            _ => PrivateKey::generate_rsa(2048),
        }
        .map_err(|e| edit_error(e.to_string()))?;
        let now = self.lock()?.now_secs();
        let dn = Name::build(&name, &unit, &organization, &email, &country);
        let serial: Vec<u8> = sign::keys::DigestAlg::Sha256.digest(&[name.as_bytes(), &now.to_be_bytes()]).into_iter().take(8).collect();
        let cert = Certificate::self_signed(&dn, &private, sign::Time::from_unix(now), 5, &serial).map_err(|e| edit_error(e.to_string()))?;
        let id = DigitalId { key: private, certificate: cert.clone(), chain: Vec::new(), friendly_name: Some(name.trim().to_string()) };
        let p12 = sign::pkcs12::write(&id, &password).map_err(|e| edit_error(e.to_string()))?;
        let dir = PathBuf::from(dir);
        std::fs::create_dir_all(&dir).map_err(io_error)?;
        let stem: String = name.trim().chars().map(|c| if c.is_alphanumeric() || c == ' ' || c == '-' { c } else { '_' }).collect();
        let path = save_new_id_file(&dir, &stem, &p12).map_err(io_error)?;
        Ok(entry_for(&path.to_string_lossy(), &cert))
    }
}

/// A photo of a signature on paper, held for the Scan tab while its frame and sensitivity change.
#[derive(uniffi::Object)]
pub struct SignatureScan {
    photo: Mutex<SignaturePhoto>,
}

impl SignatureScan {
    fn photo(&self) -> Result<std::sync::MutexGuard<'_, SignaturePhoto>, BridgeError> {
        self.photo.lock().map_err(|_| BridgeError::Internal)
    }
}

#[uniffi::export]
impl SignatureScan {
    /// The photo's size in pixels.
    pub fn size(&self) -> Result<Vec<u32>, BridgeError> {
        Ok(self.photo()?.size().to_vec())
    }

    /// Frame the signature (turning a sideways one upright).
    pub fn auto_frame(&self) -> Result<ScanFrame, BridgeError> {
        Ok(self.photo()?.auto_frame().into())
    }

    /// The photo, at most `max_side` pixels per side, for display.
    pub fn thumbnail(&self, max_side: u32) -> Result<ScanThumbnail, BridgeError> {
        let t = self.photo()?.thumbnail(max_side.max(1));
        let (width, height) = (t.width(), t.height());
        Ok(ScanThumbnail { rgba: t.into_raw(), width, height })
    }

    /// Turn the photo a quarter (`clockwise` or not); returns the frame turned with it.
    pub fn turn(&self, clockwise: bool, frame: ScanFrame) -> Result<ScanFrame, BridgeError> {
        let turn = if clockwise { Turn::Clockwise } else { Turn::CounterClockwise };
        Ok(self.photo()?.turn(turn, frame.into()).into())
    }

    /// Keep a frame inside the photo, at least one pixel large.
    pub fn clamp(&self, frame: ScanFrame) -> Result<ScanFrame, BridgeError> {
        let [w, h] = self.photo()?.size();
        Ok(PhotoRect::from(frame).clamped(w, h).into())
    }

    /// Clean the framed area into a signature image: a quick preview (`full` false) or the
    /// full-resolution result. No ink in the frame is an error that says so.
    pub fn scan(&self, frame: ScanFrame, sensitivity: u8, full: bool) -> Result<SignatureImageData, BridgeError> {
        let photo = self.photo()?.clone();
        let max_side = if full { SCAN_MAX_SIDE } else { PREVIEW_MAX_SIDE };
        let image = pdfcraft_engine::guard(|| photo.scan(frame.into(), sensitivity.min(100), max_side)).map_err(edit_error)?.map_err(|e| match e {
            ScanError::NoInk => edit_error("No signature was found in the frame. Move the frame over the signature or raise the ink sensitivity."),
            e => edit_error(e.to_string()),
        })?;
        let [w, h] = image.size();
        Ok(SignatureImageData { png: image.bytes().as_ref().clone(), width: u32::try_from(w).unwrap_or(0), height: u32::try_from(h).unwrap_or(0) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detail_lines_follow_the_appearance() {
        let a = Appearance { reason: true, location: true, ..Appearance::default() };
        let labels = AppearanceLabels::default();
        let lines = detail_lines(&a, &labels, "Ada", " Approved ", "", "2026.10.14 09:30:00 Z");
        assert_eq!(lines.len(), 4);
        assert_eq!(lines[1], "Ada");
        assert!(lines[2].ends_with("Approved"));
        let bare = Appearance { labels: false, ..a.clone() };
        assert_eq!(detail_lines(&bare, &labels, "Ada", "Ok", "", "D"), ["Ada", "Ok", "D"]);
        let nothing = Appearance { name: false, date: false, ..a };
        assert!(detail_lines(&nothing, &labels, "Ada", " ", "", "D").is_empty());
    }

    #[test]
    fn signature_strokes_without_points_place_nothing() {
        assert!(signature_at(0, [10.0, 10.0], &[vec![]], 0, "").is_none());
        assert!(signature_at(0, [10.0, 10.0], &[vec![[0.1, 0.1], [0.4, 0.2]]], 90, "").is_some());
    }
}
