//! Export, optimize, protect, redact, OCR, standards.
//!
//! the upstream app's egui UI calls these engine paths (Docs/egui-inventory.md Part B §13 and §16, Part C
//! A6, A9–A11, A13, the Protect dialog and Document Properties ▸ Security). Long work (export,
//! optimize, OCR, scan clean-up, actions) runs as a background job: the app starts it, polls
//! [`Engine::job_status`] and takes the result once it is finished.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use pdfcraft_engine::compare::OfficeFormat;
use pdfcraft_engine::export::{ExportSource, Exporter, ImageFormat};
use pdfcraft_engine::ocr::{EngineChoice, MergeStrategy, OcrGuard, OcrPage, OcrSettings, OutputMode};
use pdfcraft_engine::optimize::{Compatibility, Compression, ImageSettings, MonoCompression, MonoSettings, Preset, Settings};
use pdfcraft_engine::optimizer::{OptimizeStage, TargetSize, TargetStage};
use pdfcraft_engine::scan_clean::{ScanCleanReport, ScanCleanSettings, ScanCleaned};
use pdfcraft_engine::{
    Algorithm, Changes, DocId, Edit, EditError, HIDDEN, Hidden, NewAnnotation, OptimizeReport, OverlayFont, OverlayLook, Printing, Protection,
    REDACT_PATTERNS, REDACTION_CODE_SETS, Session, Shape, Style, rect_quad,
};

use crate::{BridgeError, DocumentSummary, Engine, doc};

mod ocr_review;

fn io(e: impl std::fmt::Display) -> BridgeError {
    BridgeError::Io { message: e.to_string() }
}

fn edit_err(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn stem(name: &str) -> String {
    name.trim_end_matches(".pdf").trim_end_matches(".PDF").to_string()
}

fn usize_of(n: u32) -> usize {
    usize::try_from(n).unwrap_or(usize::MAX)
}

fn u32_of(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

/// A file size as upstream shows it (`panels::human_size`): bytes, KB or MB with one decimal.
pub fn human_size(bytes: u64) -> String {
    let b = bytes as f64;
    if b < 1024.0 {
        format!("{bytes} B")
    } else if b < 1024.0 * 1024.0 {
        format!("{:.1} KB", b / 1024.0)
    } else {
        format!("{:.1} MB", b / (1024.0 * 1024.0))
    }
}

impl Engine {
    /// Apply one edit and return the fresh summary.
    fn convert_protect_apply_edit(&self, id: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(id), edit)?;
        self.summary_of(id)
    }

    fn convert_protect_with_doc<T>(&self, id: u64, f: impl FnOnce(&pdfcraft_engine::Document) -> Result<T, BridgeError>) -> Result<T, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(id)).ok_or(BridgeError::NoDocument)?;
        f(d)
    }
}

// MARK: - Security (Protect, Remove, Unlock, Security properties)

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ProtectAlgorithm {
    /// "Acrobat X and later (256-bit AES)"
    Aes256,
    /// "Acrobat 7.0 and later (128-bit AES)"
    Aes128,
    /// "Acrobat 5.0 and later (128-bit RC4)"
    Rc4128,
    /// "Acrobat 3.0 and later (40-bit RC4)"
    Rc440,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ProtectPrinting {
    None,
    Low,
    High,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ProtectChanges {
    None,
    Pages,
    FillSign,
    CommentFillSign,
    AnyExceptExtract,
}

/// The Protect Using Password dialog's choices (upstream `ProtectDraft`).
#[derive(Clone, Debug, uniffi::Record)]
pub struct ProtectOptions {
    /// `true`: the password is needed for Viewing; `false`: for Editing.
    pub viewing: bool,
    pub password: String,
    pub confirm: String,
    pub algorithm: ProtectAlgorithm,
    pub encrypt_metadata: bool,
    pub printing: ProtectPrinting,
    pub changes: ProtectChanges,
    pub copy: bool,
    pub accessibility: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PasswordStrength {
    Weak,
    Medium,
    Strong,
}

/// Acrobat's defaults for a new protection (`Protection::default`, `ProtectDraft::default`).
#[uniffi::export]
pub fn protect_defaults() -> ProtectOptions {
    let p = Protection::default();
    ProtectOptions {
        viewing: true,
        password: String::new(),
        confirm: String::new(),
        algorithm: algorithm_out(p.algorithm),
        encrypt_metadata: p.encrypt_metadata,
        printing: match p.printing {
            Printing::None => ProtectPrinting::None,
            Printing::Low => ProtectPrinting::Low,
            Printing::High => ProtectPrinting::High,
        },
        changes: ProtectChanges::None,
        copy: p.copy,
        accessibility: p.accessibility,
    }
}

fn algorithm_out(a: Algorithm) -> ProtectAlgorithm {
    match a {
        Algorithm::Aes256 => ProtectAlgorithm::Aes256,
        Algorithm::Aes128 => ProtectAlgorithm::Aes128,
        Algorithm::Rc4_128 => ProtectAlgorithm::Rc4128,
        _ => ProtectAlgorithm::Rc440,
    }
}

fn algorithm_in(a: ProtectAlgorithm) -> Algorithm {
    match a {
        ProtectAlgorithm::Aes256 => Algorithm::Aes256,
        ProtectAlgorithm::Aes128 => Algorithm::Aes128,
        ProtectAlgorithm::Rc4128 => Algorithm::Rc4_128,
        ProtectAlgorithm::Rc440 => Algorithm::Rc4_40,
    }
}

/// Why Apply is disabled, if it is (upstream `ProtectDraft::problem`, English).
#[uniffi::export]
pub fn protect_problem(options: ProtectOptions) -> Option<String> {
    if options.password.is_empty() {
        Some("Type a password.".into())
    } else if options.password != options.confirm {
        Some("The passwords don't match.".into())
    } else if options.algorithm != ProtectAlgorithm::Aes256 && !options.password.chars().all(|c| (' '..='~').contains(&c)) {
        Some("This compatibility level supports only plain ASCII passwords.".into())
    } else {
        None
    }
}

/// A rough password strength, as Acrobat's meter shows (upstream `protect::strength`).
#[uniffi::export]
pub fn password_strength(password: String) -> PasswordStrength {
    let pw = password.as_str();
    let classes = [
        pw.chars().any(char::is_lowercase),
        pw.chars().any(char::is_uppercase),
        pw.chars().any(|c| c.is_ascii_digit()),
        pw.chars().any(|c| !c.is_alphanumeric()),
    ]
    .iter()
    .filter(|b| **b)
    .count();
    let n = pw.chars().count();
    if n >= 12 && classes >= 3 {
        PasswordStrength::Strong
    } else if n >= 8 && classes >= 2 {
        PasswordStrength::Medium
    } else {
        PasswordStrength::Weak
    }
}

fn protection_of(o: &ProtectOptions) -> Protection {
    let algorithm = algorithm_in(o.algorithm);
    let rc4 = matches!(o.algorithm, ProtectAlgorithm::Rc4128 | ProtectAlgorithm::Rc440);
    Protection {
        open_password: o.viewing.then(|| o.password.clone()),
        permissions_password: (!o.viewing).then(|| o.password.clone()),
        printing: match o.printing {
            ProtectPrinting::None => Printing::None,
            ProtectPrinting::Low => Printing::Low,
            ProtectPrinting::High => Printing::High,
        },
        changes: match o.changes {
            ProtectChanges::None => Changes::None,
            ProtectChanges::Pages => Changes::Pages,
            ProtectChanges::FillSign => Changes::FillSign,
            ProtectChanges::CommentFillSign => Changes::CommentFillSign,
            ProtectChanges::AnyExceptExtract => Changes::AnyExceptExtract,
        },
        copy: o.copy,
        accessibility: o.accessibility,
        algorithm,
        // RC4 levels have no crypt filters: their metadata is always encrypted.
        encrypt_metadata: o.encrypt_metadata || rc4,
    }
}

/// Document Properties ▸ Security, and what the secured notice and Protect commands need.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ProtectSecurityInfo {
    /// `false`: "No security".
    pub secured: bool,
    /// "AES, 256-bit" etc.
    pub method: String,
    pub owner: bool,
    /// Protection set in this session, written by the next save.
    pub pending: bool,
    pub can_unlock: bool,
    pub allows_security_change: bool,
    /// "Not allowed", "High resolution" or "Low resolution".
    pub printing: String,
    pub modify: bool,
    pub assemble: bool,
    pub copy: bool,
    pub accessibility: bool,
    pub annotate: bool,
    pub fill_forms: bool,
    /// The file is encrypted (opened with a password, or restricted).
    pub encrypted: bool,
    /// The secured notice shows: security restricts changes and the owner password wasn't used.
    pub restricted: bool,
}

#[uniffi::export]
impl Engine {
    pub fn security_info(&self, document: u64) -> Result<ProtectSecurityInfo, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            let can_unlock = d.can_unlock();
            let allows_security_change = d.allows_security_change();
            let encrypted = d.info.encrypted;
            Ok(match d.security_summary() {
                None => ProtectSecurityInfo {
                    secured: false,
                    method: String::new(),
                    owner: false,
                    pending: false,
                    can_unlock,
                    allows_security_change,
                    printing: "Allowed".into(),
                    modify: true,
                    assemble: true,
                    copy: true,
                    accessibility: true,
                    annotate: true,
                    fill_forms: true,
                    encrypted,
                    restricted: false,
                },
                Some(sec) => {
                    let p = sec.permissions;
                    ProtectSecurityInfo {
                        secured: true,
                        method: sec.method.clone(),
                        owner: sec.owner,
                        pending: sec.pending,
                        can_unlock,
                        allows_security_change,
                        printing: if !p.print() {
                            "Not allowed".into()
                        } else if p.print_high_quality() {
                            "High resolution".into()
                        } else {
                            "Low resolution".into()
                        },
                        modify: p.modify(),
                        assemble: p.assemble(),
                        copy: p.copy(),
                        accessibility: p.extract_for_accessibility(),
                        annotate: p.annotate(),
                        fill_forms: p.fill_forms(),
                        encrypted,
                        restricted: !(sec.owner || (p.modify() && p.assemble())),
                    }
                }
            })
        })
    }

    /// Protect Using Password ▸ Apply (`Edit::Protect`; written by the next save).
    pub fn protect(&self, document: u64, options: ProtectOptions) -> Result<DocumentSummary, BridgeError> {
        if let Some(problem) = protect_problem(options.clone()) {
            return Err(edit_err(problem));
        }
        self.convert_protect_apply_edit(document, Edit::Protect(protection_of(&options)))
    }

    /// Remove security (`Edit::RemoveProtection`).
    pub fn remove_protection(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::RemoveProtection)
    }

    /// The permissions password prompt: lifts the restrictions of an open document.
    pub fn unlock(&self, document: u64, password: String) -> Result<DocumentSummary, BridgeError> {
        match self.lock()?.unlock(doc(document), &password) {
            Ok(()) => {}
            Err(EditError::WrongPassword) => return Err(BridgeError::WrongPassword),
            Err(e) => return Err(e.into()),
        }
        self.summary_of(document)
    }
}

// MARK: - Redact

/// Redaction Tool Properties: what new marks look like (upstream `RedactPrefs`).
#[derive(Clone, Debug, uniffi::Record)]
pub struct RedactLook {
    /// Box colour once applied, `None` = no box.
    pub fill: Option<Vec<f64>>,
    /// The overlay text (custom text or the picked codes), empty for none.
    pub overlay: String,
    /// "helvetica", "times" or "courier".
    pub font: String,
    /// Points; 0 = auto-size.
    pub size: f64,
    pub color: Vec<f64>,
    /// 0 left, 1 centre, 2 right.
    pub align: u8,
    pub repeat: bool,
    /// The mark's outline colour (`/C`) and opacity (`/CA`).
    pub outline: Vec<f64>,
    pub opacity: f64,
    pub author: String,
}

fn rgb(v: &[f64]) -> Option<[f64; 3]> {
    match v {
        [r, g, b] => Some([r.clamp(0.0, 1.0), g.clamp(0.0, 1.0), b.clamp(0.0, 1.0)]),
        _ => None,
    }
}

fn overlay_font(id: &str) -> OverlayFont {
    match id {
        "times" => OverlayFont::Times,
        "courier" => OverlayFont::Courier,
        _ => OverlayFont::Helvetica,
    }
}

impl RedactLook {
    fn mark(&self, page: usize, quads: Vec<[f64; 8]>) -> Edit {
        let defaults = OverlayLook::default();
        let look = OverlayLook {
            font: overlay_font(&self.font),
            size: if self.size.is_finite() { self.size.clamp(0.0, 144.0) } else { 0.0 },
            color: rgb(&self.color).unwrap_or(defaults.color),
            align: self.align.min(2),
            repeat: self.repeat,
        };
        let shape = Shape::Redact { quads, overlay: self.overlay.clone(), look };
        let mut style = Style::default_for(&shape);
        style.fill = self.fill.as_deref().and_then(rgb);
        style.color = rgb(&self.outline).unwrap_or([0.89, 0.13, 0.13]);
        style.opacity = if self.opacity.is_finite() { self.opacity.clamp(0.0, 1.0) } else { 1.0 };
        Edit::AddAnnotation(NewAnnotation { page, shape, style, contents: String::new(), author: self.author.clone() })
    }
}

/// Fonts for overlay text, in the Properties dialog's order: (id, name).
#[derive(Clone, Debug, uniffi::Record)]
pub struct NamedChoice {
    pub id: String,
    pub label: String,
}

#[uniffi::export]
pub fn redaction_overlay_fonts() -> Vec<NamedChoice> {
    OverlayFont::ALL
        .iter()
        .map(|f| NamedChoice {
            id: match f {
                OverlayFont::Times => "times",
                OverlayFont::Courier => "courier",
                _ => "helvetica",
            }
            .into(),
            label: f.name().into(),
        })
        .collect()
}

/// Find text and redact ▸ Patterns.
#[uniffi::export]
pub fn redaction_patterns() -> Vec<NamedChoice> {
    REDACT_PATTERNS.iter().map(|p| NamedChoice { id: p.id().into(), label: p.label().into() }).collect()
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct RedactionCodeSetInfo {
    pub id: String,
    pub name: String,
    pub codes: Vec<String>,
}

#[uniffi::export]
pub fn redaction_code_sets() -> Vec<RedactionCodeSetInfo> {
    REDACTION_CODE_SETS
        .iter()
        .map(|s| RedactionCodeSetInfo { id: s.id.into(), name: s.name.into(), codes: s.codes.iter().map(|c| (*c).to_string()).collect() })
        .collect()
}

/// The overlay text for the picked codes of a code set (empty when none fit).
#[uniffi::export]
pub fn redaction_code_overlay(set: String, codes: Vec<String>) -> String {
    let Some(s) = REDACTION_CODE_SETS.iter().find(|s| s.id == set) else { return String::new() };
    let picked: Vec<&str> = codes.iter().map(String::as_str).filter(|c| s.codes.contains(c)).collect();
    s.overlay(&picked).unwrap_or_default()
}

/// "{n} word(s) or phrase(s)" under the word list.
#[uniffi::export]
pub fn redaction_word_count(words: String) -> u32 {
    u32_of(pdfcraft_engine::redact_word_list(&words).len())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum RedactSearchMode {
    Phrase,
    Words,
    Patterns,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct RedactSearch {
    pub mode: RedactSearchMode,
    pub text: String,
    pub words: String,
    pub case_sensitive: bool,
    pub whole_words: bool,
    /// A pattern id from [`redaction_patterns`].
    pub pattern: String,
}

/// One comment's area on a page, for the redaction hover fill.
#[derive(Clone, Debug, uniffi::Record)]
pub struct RedactHoverArea {
    /// The comment is a redaction mark (`/Subtype /Redact`).
    pub redaction: bool,
    /// View-space rectangles, four numbers (x, y, width, height) each.
    pub rects: Vec<f32>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct RedactSearchResult {
    /// Matches marked.
    pub found: u32,
    pub summary: DocumentSummary,
}

fn text_renderer(d: &pdfcraft_engine::Document) -> pdfcraft_render::PageRenderer {
    let config = pdfcraft_render::RenderConfig { password: d.password.as_deref().map(Arc::from), ..Default::default() };
    pdfcraft_render::PageRenderer::new(d.bytes.clone(), config)
}

fn page_text(r: &mut pdfcraft_render::PageRenderer, page: usize) -> Option<Arc<pdfcraft_render::PageText>> {
    r.render(pdfcraft_render::RenderRequest { page, kind: pdfcraft_render::RequestKind::Text, scale: 1.0, ..Default::default() }).text
}

/// The text of `page`, kept for the last page asked about: the Redact tool asks on every pointer
/// move (the cursor over text, the live preview of a text drag).
fn cached_page_text(document: u64, d: &pdfcraft_engine::Document, page: u32) -> Result<Option<Arc<pdfcraft_render::PageText>>, BridgeError> {
    type Last = Option<((u64, u64, u32), Option<Arc<pdfcraft_render::PageText>>)>;
    static LAST: Mutex<Last> = Mutex::new(None);
    let key = (document, d.edit_generation(), page);
    let mut last = LAST.lock().map_err(|_| BridgeError::Internal)?;
    if let Some((k, t)) = last.as_ref()
        && *k == key
    {
        return Ok(t.clone());
    }
    let mut r = text_renderer(d);
    let t = page_text(&mut r, usize_of(page));
    *last = Some((key, t.clone()));
    Ok(t)
}

#[uniffi::export]
impl Engine {
    /// Redaction marks waiting to be applied (the panel footer's count).
    pub fn redaction_mark_count(&self, document: u64) -> Result<u32, BridgeError> {
        self.convert_protect_with_doc(document, |d| Ok(u32_of(d.redaction_marks())))
    }

    /// The Redact tool's drag on page `page`, in page view space (points from the top-left after
    /// `/Rotate`): a press on text marks the text from there to the release, as a selection
    /// would; a press elsewhere marks the box (at least 3 points each way). `None` when nothing
    /// was marked.
    pub fn redact_drag(&self, document: u64, page: u32, start: Vec<f32>, end: Vec<f32>, look: RedactLook) -> Result<Option<DocumentSummary>, BridgeError> {
        let (&[sx, sy], &[ex, ey]) = (start.as_slice(), end.as_slice()) else { return Err(edit_err("a drag needs two points")) };
        let page = usize_of(page);
        let edit = self.convert_protect_with_doc(document, |d| {
            let info = d.info.pages.get(page).ok_or_else(|| edit_err("there is no such page"))?;
            let text = cached_page_text(document, d, u32_of(page))?;
            if let Some(t) = text.as_ref().filter(|t| t.glyph_at(sx, sy).is_some()) {
                let (Some(a), Some(b)) = (t.nearest(sx, sy), t.nearest(ex, ey)) else { return Ok(None) };
                let range = a.min(b)..a.max(b).saturating_add(1);
                let quads: Vec<[f64; 8]> = t.line_rects(range).into_iter().map(|r| info.view_rect_to_quad(r)).collect();
                return Ok((!quads.is_empty()).then(|| look.mark(page, quads)));
            }
            let (x0, x1) = (sx.min(ex).max(0.0), sx.max(ex).min(info.width));
            let (y0, y1) = (sy.min(ey).max(0.0), sy.max(ey).min(info.height));
            if x1 - x0 < 3.0 || y1 - y0 < 3.0 {
                return Ok(None);
            }
            let a = info.view_to_user(x0, y0);
            let b = info.view_to_user(x1, y1);
            Ok(Some(look.mark(page, vec![rect_quad([a[0] as f64, a[1] as f64, b[0] as f64, b[1] as f64])])))
        })?;
        match edit {
            Some(e) => self.convert_protect_apply_edit(document, e).map(Some),
            None => Ok(None),
        }
    }

    /// Whether a view-space point on `page` is over text (the Redact tool's cursor).
    pub fn redact_point_is_text(&self, document: u64, page: u32, x: f32, y: f32) -> Result<bool, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            Ok(cached_page_text(document, d, page)?.is_some_and(|t| t.glyph_at(x, y).is_some()))
        })
    }

    /// The live preview of a Redact drag that began on text: the view-space line rectangles
    /// (x, y, width, height per line) the release would mark, as [`Engine::redact_drag`] marks
    /// them. Empty when the press is not on text (the preview is then the box being drawn).
    pub fn redact_drag_preview(&self, document: u64, page: u32, start: Vec<f32>, end: Vec<f32>) -> Result<Vec<f32>, BridgeError> {
        let (&[sx, sy], &[ex, ey]) = (start.as_slice(), end.as_slice()) else { return Err(edit_err("a drag needs two points")) };
        self.convert_protect_with_doc(document, |d| {
            let text = cached_page_text(document, d, page)?;
            let Some(t) = text.filter(|t| t.glyph_at(sx, sy).is_some()) else { return Ok(Vec::new()) };
            let (Some(a), Some(b)) = (t.nearest(sx, sy), t.nearest(ex, ey)) else { return Ok(Vec::new()) };
            let range = a.min(b)..a.max(b).saturating_add(1);
            Ok(t.line_rects(range).into_iter().flat_map(|[x0, y0, x1, y1]| [x0.min(x1), y0.min(y1), (x1 - x0).abs(), (y1 - y0).abs()]).collect())
        })
    }

    /// The comments on `page` in paint order, as view-space rectangles (x, y, width, height per
    /// marked area), flagged when a comment is a redaction mark: a mark under the pointer shows
    /// its hover fill, unless another comment drawn above it is the one there (upstream
    /// `comments::paint_page`). Empty while comments are hidden.
    pub fn redaction_hover_areas(&self, document: u64, page: u32) -> Result<Vec<RedactHoverArea>, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            let page = usize_of(page);
            let Some(info) = d.info.pages.get(page) else { return Ok(Vec::new()) };
            if d.comments_hidden() {
                return Ok(Vec::new());
            }
            let view = |r: [f32; 4]| -> [f32; 4] {
                let pts = [(r[0], r[1]), (r[2], r[3]), (r[0], r[3]), (r[2], r[1])].map(|(x, y)| info.user_to_view(x, y));
                let (xs, ys) = (pts.map(|p| p[0]), pts.map(|p| p[1]));
                let (x0, x1) = (xs.iter().copied().fold(f32::MAX, f32::min), xs.iter().copied().fold(f32::MIN, f32::max));
                let (y0, y1) = (ys.iter().copied().fold(f32::MAX, f32::min), ys.iter().copied().fold(f32::MIN, f32::max));
                [x0, y0, x1 - x0, y1 - y0]
            };
            let mut list: Vec<_> = d.info.annotations.iter().filter(|a| a.page == page && a.is_comment() && a.subtype != "Popup").collect();
            list.sort_by_key(|a| a.index);
            Ok(list
                .into_iter()
                .map(|a| {
                    let user: Vec<[f32; 4]> = if a.quads.is_empty() {
                        vec![a.shown_rect(info.rotation)]
                    } else {
                        a.quads
                            .iter()
                            .map(|q| {
                                let (xs, ys) = ([q[0], q[2], q[4], q[6]], [q[1], q[3], q[5], q[7]]);
                                [
                                    xs.iter().copied().fold(f32::MAX, f32::min),
                                    ys.iter().copied().fold(f32::MAX, f32::min),
                                    xs.iter().copied().fold(f32::MIN, f32::max),
                                    ys.iter().copied().fold(f32::MIN, f32::max),
                                ]
                            })
                            .collect()
                    };
                    RedactHoverArea { redaction: a.subtype == "Redact", rects: user.into_iter().flat_map(view).collect() }
                })
                .collect())
        })
    }

    /// Mark a text selection made before the Redact tool was chosen (`redact.mark` with text
    /// selected): `quads` are the selection's PDF quads, eight numbers each.
    pub fn redact_mark_quads(&self, document: u64, page: u32, quads: Vec<f64>, look: RedactLook) -> Result<DocumentSummary, BridgeError> {
        let quads: Vec<[f64; 8]> = quads.chunks_exact(8).filter_map(|c| <[f64; 8]>::try_from(c).ok()).collect();
        if quads.is_empty() {
            return Err(edit_err("select some text first"));
        }
        let page = usize_of(page);
        self.convert_protect_with_doc(document, |d| d.info.pages.get(page).map(|_| ()).ok_or_else(|| edit_err("there is no such page")))?;
        self.convert_protect_apply_edit(document, look.mark(page, quads))
    }

    /// Redact pages ("Mark Page Range"): one mark over each page's crop box.
    pub fn redact_pages(&self, document: u64, pages: Vec<u32>, look: RedactLook) -> Result<DocumentSummary, BridgeError> {
        let mut edits = self.convert_protect_with_doc(document, |d| {
            Ok(pages
                .iter()
                .filter_map(|&p| {
                    let p = usize_of(p);
                    let c = d.info.pages.get(p)?.crop;
                    Some(look.mark(p, vec![rect_quad([c[0] as f64, c[1] as f64, c[2] as f64, c[3] as f64])]))
                })
                .collect::<Vec<_>>())
        })?;
        match edits.len() {
            0 => self.summary_of(document),
            1 => {
                let one = edits.remove(0);
                self.convert_protect_apply_edit(document, one)
            }
            _ => self.convert_protect_apply_edit(document, Edit::Batch { label: "Mark pages for redaction".into(), edits }),
        }
    }

    /// Find text and redact ▸ Mark all: every match on every page becomes a mark.
    pub fn redact_search(&self, document: u64, search: RedactSearch, look: RedactLook) -> Result<RedactSearchResult, BridgeError> {
        let needles = match search.mode {
            RedactSearchMode::Phrase if !search.text.trim().is_empty() => vec![search.text.clone()],
            RedactSearchMode::Words => pdfcraft_engine::redact_word_list(&search.words),
            _ => Vec::new(),
        };
        let pattern = REDACT_PATTERNS.iter().copied().find(|p| p.id() == search.pattern);
        if search.mode != RedactSearchMode::Patterns && needles.is_empty() {
            return Ok(RedactSearchResult { found: 0, summary: self.summary_of(document)? });
        }
        // Reading every page's text happens outside the session lock.
        let (mut r, pages) = self.convert_protect_with_doc(document, |d| Ok((text_renderer(d), d.info.pages.clone())))?;
        let edits = {
            let mut edits = Vec::new();
            for (page, info) in pages.iter().enumerate() {
                let Some(text) = page_text(&mut r, page) else { continue };
                let hits: Vec<std::ops::Range<usize>> = match (search.mode, pattern) {
                    (RedactSearchMode::Patterns, Some(p)) => text.find_with(|c| pdfcraft_engine::find_pattern(p, c)),
                    (RedactSearchMode::Patterns, None) => Vec::new(),
                    _ => needles.iter().flat_map(|w| text.find_opts(w, search.case_sensitive, search.whole_words)).collect(),
                };
                for h in hits {
                    let quads: Vec<[f64; 8]> = text.line_rects(h).into_iter().map(|r| info.view_rect_to_quad(r)).collect();
                    if !quads.is_empty() {
                        edits.push(look.mark(page, quads));
                    }
                }
            }
            edits
        };
        let found = u32_of(edits.len());
        let summary =
            if edits.is_empty() { self.summary_of(document)? } else { self.convert_protect_apply_edit(document, Edit::Batch { label: "Mark for redaction".into(), edits })? };
        Ok(RedactSearchResult { found, summary })
    }

    /// Apply redactions: remove what every mark covers, for good.
    pub fn apply_redactions(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::ApplyRedactions { pages: None })
    }

    /// The pages that have redaction marks (0-based).
    pub fn redaction_mark_pages(&self, document: u64) -> Result<Vec<u32>, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            Ok(d.redaction_mark_pages().into_iter().map(u32_of).collect())
        })
    }

    /// The marked pages whose content can't be redacted (0-based): the pages Redact as Image
    /// would turn into pictures. Every marked page when none is refused on its own.
    pub fn redaction_refused_pages(&self, document: u64) -> Result<Vec<u32>, BridgeError> {
        self.convert_protect_with_doc(document, |d| Ok(refused_or_all(d).into_iter().map(u32_of).collect()))
    }

    /// Redact as Image, when applying is refused: each refused page becomes a picture of itself
    /// (300 dpi), and every mark is applied, on the pictures and the other pages alike. The
    /// pictured pages' text can no longer be selected or searched.
    pub fn redact_as_image(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        let (pages, bytes) = self.convert_protect_with_doc(document, |d| {
            let pages = refused_or_all(d);
            if pages.is_empty() {
                return Err(BridgeError::Edit { message: "there are no redaction marks to apply".into() });
            }
            let bytes = pdfcraft_engine::print_raster::redaction_pictures(d, &pages, 300.0).map_err(|message| BridgeError::Edit { message })?;
            Ok((pages, bytes))
        })?;
        self.convert_protect_apply_edit(document, Edit::RedactAsImage { pages, name: "redaction.pdf".into(), bytes: std::sync::Arc::new(bytes) })
    }

    /// Clear all: remove the marks without applying them.
    pub fn clear_redactions(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::ClearRedactions)
    }

    /// Remove Hidden Information: what each category would remove, in the dialog's order.
    pub fn hidden_info(&self, document: u64) -> Result<Vec<HiddenItem>, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            Ok(d.hidden_info().into_iter().map(|(h, n)| HiddenItem { id: h.id().into(), label: h.label().into(), count: u32_of(n) }).collect())
        })
    }

    pub fn remove_hidden(&self, document: u64, ids: Vec<String>) -> Result<DocumentSummary, BridgeError> {
        let which: Vec<Hidden> = ids.iter().filter_map(|id| Hidden::from_id(id)).collect();
        self.convert_protect_apply_edit(document, Edit::RemoveHidden { which })
    }

    pub fn sanitize(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::Sanitize)
    }
}

/// Redact as Image's pages: those refused on their own, or (refused only together, or by the
/// final check) every marked page.
fn refused_or_all(d: &pdfcraft_engine::Document) -> Vec<usize> {
    let refused = d.redaction_refused_pages();
    if refused.is_empty() { d.redaction_mark_pages() } else { refused }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct HiddenItem {
    pub id: String,
    pub label: String,
    pub count: u32,
}

/// Every Remove Hidden Information category, as (id, label), in order.
#[uniffi::export]
pub fn hidden_categories() -> Vec<NamedChoice> {
    HIDDEN.iter().map(|h| NamedChoice { id: h.id().into(), label: h.label().into() }).collect()
}

// MARK: - Background jobs

#[derive(Clone, Debug, Default, uniffi::Record)]
pub struct JobStatus {
    /// The progress line ("Optimizing… image 4 of 10").
    pub label: String,
    pub fraction: f32,
    pub done: u32,
    pub total: u32,
    pub cancelling: bool,
    pub finished: bool,
    /// The final message, once finished (or the failure).
    pub message: Option<String>,
    pub failed: bool,
}

enum JobResult {
    None,
    /// An optimization's copy; with `target`, a target-size search's.
    Optimized { doc: DocId, reduce: bool, result: Result<(Arc<Vec<u8>>, OptimizeReport), EditError>, target: Option<TargetSize> },
    Ocr { doc: DocId, guard: OcrGuard, editable: bool, result: Result<Vec<OcrPage>, String> },
    ScanClean { doc: DocId, result: Result<ScanCleaned, EditError> },
}

struct Job {
    state: Mutex<JobStatus>,
    cancel: AtomicBool,
    result: Mutex<JobResult>,
}

impl Job {
    fn set(&self, f: impl FnOnce(&mut JobStatus)) {
        if let Ok(mut s) = self.state.lock() {
            f(&mut s);
        }
    }

    fn finish(&self, message: Option<String>, failed: bool) {
        self.set(|s| {
            s.finished = true;
            s.fraction = 1.0;
            s.message = message;
            s.failed = failed;
        });
    }

    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
}

fn jobs() -> &'static Mutex<HashMap<u64, Arc<Job>>> {
    static JOBS: OnceLock<Mutex<HashMap<u64, Arc<Job>>>> = OnceLock::new();
    JOBS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn new_job(label: String, total: usize) -> Result<(u64, Arc<Job>), BridgeError> {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let job = Arc::new(Job {
        state: Mutex::new(JobStatus { label, total: u32_of(total), ..Default::default() }),
        cancel: AtomicBool::new(false),
        result: Mutex::new(JobResult::None),
    });
    jobs().lock().map_err(|_| BridgeError::Internal)?.insert(id, job.clone());
    Ok((id, job))
}

fn job(id: u64) -> Result<Arc<Job>, BridgeError> {
    jobs().lock().map_err(|_| BridgeError::Internal)?.get(&id).cloned().ok_or_else(|| edit_err("That task is no longer running."))
}

fn drop_job(id: u64) {
    if let Ok(mut j) = jobs().lock() {
        j.remove(&id);
    }
}

fn take_result(id: u64) -> Result<JobResult, BridgeError> {
    let j = job(id)?;
    let r = j.result.lock().map(|mut r| std::mem::replace(&mut *r, JobResult::None)).map_err(|_| BridgeError::Internal)?;
    drop_job(id);
    Ok(r)
}

/// Run `work` on a named worker thread; a thread that can't start reports the failure.
fn spawn(name: &str, job: Arc<Job>, work: impl FnOnce(&Job) + Send + 'static) {
    let j = job.clone();
    let started = std::thread::Builder::new().name(name.into()).spawn(move || {
        let outcome = pdfcraft_engine::guard(|| work(&j));
        if let Err(panic) = outcome {
            j.finish(Some(format!("The task stopped unexpectedly: {panic}")), true);
        }
    });
    if let Err(e) = started {
        job.finish(Some(e.to_string()), true);
    }
}

#[uniffi::export]
impl Engine {
    /// The progress of a background job.
    pub fn job_status(&self, job_id: u64) -> Result<JobStatus, BridgeError> {
        let j = job(job_id)?;
        let s = j.state.lock().map(|s| s.clone()).map_err(|_| BridgeError::Internal)?;
        Ok(s)
    }

    /// Ask a job to stop (it ends at its next check).
    pub fn cancel_job(&self, job_id: u64) -> Result<(), BridgeError> {
        let j = job(job_id)?;
        j.cancel.store(true, Ordering::Relaxed);
        j.set(|s| {
            s.cancelling = true;
            if !s.finished {
                s.label = "Cancelling…".into();
            }
        });
        Ok(())
    }

    /// Forget a finished job whose result isn't needed.
    pub fn forget_job(&self, job_id: u64) {
        drop_job(job_id);
    }
}

// MARK: - Export

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OfficeKind {
    Docx,
    Pptx,
    Html,
    Rtf,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ExportKind {
    Image,
    Text,
    AllImages,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ExportImageFormat {
    Png,
    Jpeg,
    Tiff,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ExportOptions {
    pub kind: ExportKind,
    /// 0-based pages.
    pub pages: Vec<u32>,
    pub dpi: f64,
    pub format: ExportImageFormat,
    /// JPEG quality 10–100.
    pub quality: u8,
    /// All images: skip images smaller than this on their shorter side.
    pub min_side: u32,
}

fn office(kind: OfficeKind) -> OfficeFormat {
    match kind {
        OfficeKind::Docx => OfficeFormat::Docx,
        OfficeKind::Pptx => OfficeFormat::Pptx,
        OfficeKind::Html => OfficeFormat::Html,
        OfficeKind::Rtf => OfficeFormat::Rtf,
    }
}

/// The file extension an Office export is saved with.
#[uniffi::export]
pub fn office_extension(kind: OfficeKind) -> String {
    office(kind).extension().to_string()
}

fn export_run(src: ExportSource, o: &ExportOptions, stem: &str, dir: &std::path::Path, job: &Job) -> String {
    let pages: Vec<usize> = o.pages.iter().map(|p| usize_of(*p)).collect();
    let total = pages.len();
    // Never over a file that is already there: "notes.txt" may be the user's own.
    let sink = |name: &str, bytes: &[u8]| {
        let target = free_name(dir, name).ok_or_else(|| format!("{name}: no free file name"))?;
        crate::document::replace_file(&target, bytes).map_err(|e| format!("{name}: {e}"))
    };
    let progress = |done: usize| {
        job.set(|s| {
            s.done = u32_of(done);
            s.fraction = if total == 0 { 1.0 } else { done as f32 / total as f32 };
            s.label = format!("Exporting… {done} of {total}");
        })
    };
    let stopped = |e: &dyn std::fmt::Display| format!("Export stopped: {e}");
    match o.kind {
        ExportKind::AllImages => {
            let out = match pdfcraft_engine::export::extract_images(&src, &pages, o.min_side) {
                Ok(out) => out,
                Err(e) => return stopped(&e),
            };
            for (k, img) in out.images.iter().enumerate() {
                if let Err(e) = sink(&pdfcraft_engine::export::image_file_name(stem, img, k + 1, src.pages), &img.data) {
                    return stopped(&e);
                }
            }
            let n = out.images.len();
            let mut msg = if n == 1 { "Exported 1 image".to_string() } else { format!("Exported {n} images") };
            if let Some(first) = out.skipped.first() {
                msg.push_str(&format!(" ({} not exported: {})", out.skipped.len(), first.2));
            }
            msg
        }
        ExportKind::Image => {
            let format = match o.format {
                ExportImageFormat::Png => ImageFormat::Png,
                ExportImageFormat::Jpeg => ImageFormat::Jpeg { quality: o.quality.clamp(10, 100) },
                ExportImageFormat::Tiff => ImageFormat::Tiff,
            };
            let mut ex = Exporter::from_source(src);
            let mut done = 0;
            let result = ex.images(&pages, o.dpi, format, |p, img| {
                if job.cancelled() {
                    return Err("cancelled".to_string());
                }
                sink(&format!("{stem}_page_{}.{}", p + 1, format.extension()), &img)?;
                done += 1;
                progress(done);
                Ok(())
            });
            if let Err(e) = result {
                return stopped(&e);
            }
            let mut msg = if total == 1 { "Exported 1 image".to_string() } else { format!("Exported {total} images") };
            let lowered: Vec<f64> = pages.iter().map(|p| ex.dpi_used(*p, o.dpi)).filter(|used| *used < o.dpi.clamp(18.0, 1200.0) - 0.5).collect();
            if let Some(lowest) = lowered.iter().copied().reduce(f64::min) {
                msg.push_str(&format!(" ({} at {} dpi, the largest size they can be drawn at)", lowered.len(), lowest.floor()));
            }
            msg
        }
        ExportKind::Text => {
            let mut ex = Exporter::from_source(src);
            match ex.text_of(&pages).and_then(|text| sink(&format!("{stem}.txt"), text.as_bytes())) {
                Ok(()) => {
                    if total == 1 {
                        "Exported the text of 1 page".to_string()
                    } else {
                        format!("Exported the text of {total} pages")
                    }
                }
                Err(e) => stopped(&e),
            }
        }
    }
}

#[uniffi::export]
impl Engine {
    /// Export a PDF ▸ Word, PowerPoint, HTML or RTF, written to `path`.
    pub fn export_office(&self, document: u64, kind: OfficeKind, path: String) -> Result<(), BridgeError> {
        let bytes = self.convert_protect_with_doc(document, |d| {
            d.check_copying()?;
            Ok(d.export_office(office(kind)))
        })?;
        crate::document::replace_file(path.as_ref(), &bytes).map_err(|e| io(format!("Couldn't write {path}: {e}")))
    }

    /// The default file stem for exports ("notes" for "notes.pdf").
    pub fn export_stem(&self, document: u64) -> Result<String, BridgeError> {
        self.convert_protect_with_doc(document, |d| Ok(stem(&d.name)))
    }

    /// Export to Image, Text or All Images into `folder`, in the background. The final message
    /// is "{msg} to {folder}".
    pub fn start_export(&self, document: u64, options: ExportOptions, folder: String) -> Result<u64, BridgeError> {
        if options.pages.is_empty() {
            return Err(edit_err("Choose at least one page."));
        }
        let (src, name) = self.convert_protect_with_doc(document, |d| {
            d.check_copying()?;
            // The name may come from the document (an attachment opened from it): keep it inside
            // the chosen folder.
            let name = super::organize::file_stem_from_user(&stem(&d.name));
            Ok((d.export_source(), if name.is_empty() { "document".to_owned() } else { name }))
        })?;
        let (id, j) = new_job(String::new(), options.pages.len())?;
        spawn("maestro-export", j, move |job| {
            let dir = std::path::PathBuf::from(&folder);
            let msg = export_run(src, &options, &name, &dir, job);
            let failed = msg.starts_with("Export stopped");
            job.finish(Some(format!("{msg} to {folder}")), failed);
        });
        Ok(id)
    }
}

// MARK: - Optimize (Reduce file size, PDF Optimizer, Space audit)

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ImageCompressionKind {
    Jpeg,
    Zip,
    Retain,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MonoCompressionKind {
    CcittG4,
    Jbig2,
    /// The smaller of CCITT Group 4 and a lossless JBIG2 generic region (Reduce File Size's choice).
    Jbig2Lossless,
    Retain,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ImageOptions {
    pub downsample: bool,
    pub target_ppi: f64,
    pub above_ppi: f64,
    pub compression: ImageCompressionKind,
    /// JPEG quality (1–100).
    pub quality: u8,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MonoOptions {
    pub downsample: bool,
    pub target_ppi: f64,
    pub above_ppi: f64,
    pub compression: MonoCompressionKind,
}

/// The PDF Optimizer's choices (`optimize::Settings` plus the discarded categories).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OptimizeOptions {
    /// "retain", "1.4" … "2.0".
    pub compatibility: String,
    pub merge_fragments: bool,
    pub color: ImageOptions,
    pub gray: ImageOptions,
    pub mono: MonoOptions,
    pub discard_thumbnails: bool,
    pub discard_alternate_images: bool,
    pub discard_tags: bool,
    pub discard_print_settings: bool,
    pub flate_unencoded: bool,
    pub object_streams: bool,
    pub lzw_to_flate: bool,
    pub remove_invalid_links: bool,
    pub remove_unreferenced_dests: bool,
    /// Keep one copy of each font program, image or other stream stored more than once, however
    /// each is encoded (on in Reduce File Size).
    pub dedupe_streams: bool,
    /// Split a page that is one colour or grey scan into a low-resolution background, a 1-bit
    /// text mask and the text's colour (on in Reduce File Size).
    pub mrc_scans: bool,
    /// The Maximum preset's extra lossless work: Zopfli for every Flate stream (much slower) and
    /// progressive JPEGs where smaller.
    pub max_effort: bool,
    /// Write the numbers in page content and forms with five significant digits.
    pub round_numbers: bool,
    /// Remove Hidden Information categories to discard (ids).
    pub discard: Vec<String>,
}

fn image_out(s: ImageSettings) -> ImageOptions {
    let (compression, quality) = match s.compression {
        Compression::Jpeg(q) => (ImageCompressionKind::Jpeg, q),
        Compression::Flate => (ImageCompressionKind::Zip, 60),
        Compression::Retain => (ImageCompressionKind::Retain, 60),
    };
    ImageOptions { downsample: s.downsample, target_ppi: s.target_ppi, above_ppi: s.above_ppi, compression, quality }
}

fn image_in(o: &ImageOptions) -> ImageSettings {
    let ppi = |v: f64| if v.is_finite() { v.clamp(9.0, 2400.0) } else { 150.0 };
    let target = ppi(o.target_ppi);
    ImageSettings {
        downsample: o.downsample,
        target_ppi: target,
        above_ppi: ppi(o.above_ppi).max(target),
        compression: match o.compression {
            ImageCompressionKind::Jpeg => Compression::Jpeg(o.quality.clamp(1, 100)),
            ImageCompressionKind::Zip => Compression::Flate,
            ImageCompressionKind::Retain => Compression::Retain,
        },
    }
}

fn options_out(s: &Settings, discard: &[Hidden]) -> OptimizeOptions {
    OptimizeOptions {
        compatibility: s.compatibility.name().into(),
        merge_fragments: s.merge_fragments,
        color: image_out(s.color),
        gray: image_out(s.gray),
        mono: MonoOptions {
            downsample: s.mono.downsample,
            target_ppi: s.mono.target_ppi,
            above_ppi: s.mono.above_ppi,
            compression: match s.mono.compression {
                MonoCompression::CcittG4 => MonoCompressionKind::CcittG4,
                MonoCompression::Jbig2 => MonoCompressionKind::Jbig2,
                MonoCompression::Jbig2Lossless => MonoCompressionKind::Jbig2Lossless,
                MonoCompression::Retain => MonoCompressionKind::Retain,
            },
        },
        discard_thumbnails: s.discard_thumbnails,
        discard_alternate_images: s.discard_alternate_images,
        discard_tags: s.discard_tags,
        discard_print_settings: s.discard_print_settings,
        flate_unencoded: s.flate_unencoded,
        object_streams: s.object_streams,
        lzw_to_flate: s.lzw_to_flate,
        remove_invalid_links: s.remove_invalid_links,
        remove_unreferenced_dests: s.remove_unreferenced_dests,
        dedupe_streams: s.dedupe_streams,
        mrc_scans: s.mrc_scans,
        max_effort: s.max_effort,
        round_numbers: s.round_numbers,
        discard: discard.iter().map(|h| h.id().to_string()).collect(),
    }
}

fn settings_in(o: &OptimizeOptions) -> (Settings, Vec<Hidden>) {
    let ppi = |v: f64| if v.is_finite() { v.clamp(9.0, 2400.0) } else { 300.0 };
    let mono_target = ppi(o.mono.target_ppi);
    let s = Settings {
        compatibility: Compatibility::from_name(&o.compatibility).unwrap_or_default(),
        merge_fragments: o.merge_fragments,
        color: image_in(&o.color),
        gray: image_in(&o.gray),
        mono: MonoSettings {
            downsample: o.mono.downsample,
            target_ppi: mono_target,
            above_ppi: ppi(o.mono.above_ppi).max(mono_target),
            compression: match o.mono.compression {
                MonoCompressionKind::CcittG4 => MonoCompression::CcittG4,
                MonoCompressionKind::Jbig2 => MonoCompression::Jbig2,
                MonoCompressionKind::Jbig2Lossless => MonoCompression::Jbig2Lossless,
                MonoCompressionKind::Retain => MonoCompression::Retain,
            },
        },
        discard_thumbnails: o.discard_thumbnails,
        discard_alternate_images: o.discard_alternate_images,
        discard_tags: o.discard_tags,
        discard_print_settings: o.discard_print_settings,
        flate_unencoded: o.flate_unencoded,
        object_streams: o.object_streams,
        lzw_to_flate: o.lzw_to_flate,
        remove_invalid_links: o.remove_invalid_links,
        remove_unreferenced_dests: o.remove_unreferenced_dests,
        dedupe_streams: o.dedupe_streams,
        mrc_scans: o.mrc_scans,
        max_effort: o.max_effort,
        round_numbers: o.round_numbers,
    };
    let discard = o.discard.iter().filter_map(|id| Hidden::from_id(id)).collect();
    (s, discard)
}

/// Reduce File Size's choices (`Settings::default`), which the Optimizer opens with.
#[uniffi::export]
pub fn optimize_defaults() -> OptimizeOptions {
    options_out(&Settings::default(), &[])
}

/// The Optimizer's presets: "standard", "mobile", "maximum".
#[uniffi::export]
pub fn optimize_preset(name: String) -> OptimizeOptions {
    let p = Preset::from_name(&name).unwrap_or(Preset::Standard);
    options_out(&p.settings(), &[])
}

/// The preset the options are, if any ("Custom" otherwise). Discarded categories don't count.
#[uniffi::export]
pub fn optimize_preset_of(options: OptimizeOptions) -> Option<String> {
    let (s, _) = settings_in(&options);
    Preset::of(&s).map(|p| p.name().to_string())
}

/// The Compatibility choices: "retain", "1.4" … "2.0".
#[uniffi::export]
pub fn optimize_compatibilities() -> Vec<String> {
    Compatibility::ALL.iter().map(|c| c.name().to_string()).collect()
}

/// "Compress document structure (object streams)" as it applies (off for PDF 1.4).
#[uniffi::export]
pub fn optimize_effective_object_streams(options: OptimizeOptions) -> bool {
    settings_in(&options).0.effective_object_streams()
}

/// Acrobat's JPEG quality steps: (name, value).
#[derive(Clone, Debug, uniffi::Record)]
pub struct QualityStep {
    pub name: String,
    pub value: u8,
}

#[uniffi::export]
pub fn optimize_qualities() -> Vec<QualityStep> {
    pdfcraft_engine::optimize::QUALITIES.iter().map(|(n, v)| QualityStep { name: (*n).into(), value: *v }).collect()
}

fn stage_label(stage: OptimizeStage) -> String {
    match stage {
        OptimizeStage::Discarding => "Optimizing… removing user data".into(),
        OptimizeStage::Fragments => "Optimizing… merging image fragments".into(),
        OptimizeStage::Deduplicating => "Optimizing… removing duplicate fonts and images".into(),
        OptimizeStage::Scans { done, total } => format!("Optimizing… looking at page {} of {} for scans", (done + 1).min(total.max(1)), total.max(1)),
        OptimizeStage::Images { done, total } => format!("Optimizing… image {} of {}", (done + 1).min(total.max(1)), total.max(1)),
        OptimizeStage::CleaningUp => "Optimizing… cleaning up".into(),
        OptimizeStage::Merging => "Optimizing… merging identical objects".into(),
        OptimizeStage::Writing => "Optimizing… writing the copy".into(),
    }
}

fn target_label(stage: TargetStage) -> String {
    format!("Try {} of up to {}: {}", (stage.attempt + 1).min(stage.attempts.max(1)), stage.attempts.max(1), stage_label(stage.stage))
}

fn plural(n: usize, one: &str, many: &str) -> String {
    if n == 1 { one.replace("{n}", "1") } else { many.replace("{n}", &n.to_string()) }
}

fn optimize_detail(r: &OptimizeReport) -> String {
    let o = &r.optimize;
    let mut parts = Vec::new();
    let images = o.images_resampled + o.images_recompressed;
    if images > 0 {
        parts.push(plural(images, "{n} image optimized", "{n} images optimized"));
    }
    let discarded: usize = r.discarded.iter().map(|(_, n)| n).sum();
    if discarded > 0 {
        parts.push(plural(discarded, "{n} item discarded", "{n} items discarded"));
    }
    if parts.is_empty() { String::new() } else { format!("; {}", parts.join(", ")) }
}

/// What an optimization made, before it is saved.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OptimizeOutcome {
    /// Save the copy (ask where); `false` when nothing needs saving and `message` says why.
    pub save: bool,
    /// "<stem> (reduced).pdf" / "<stem> (optimized).pdf".
    pub suggested_name: String,
    pub folder: Option<String>,
    pub message: Option<String>,
}

/// What a target-size search ([`Engine::start_target_size`]) made, before it is saved with
/// [`Engine::save_optimized`].
#[derive(Clone, Debug, uniffi::Record)]
pub struct TargetSizeOutcome {
    /// Save the copy (ask where); `false` when there is none worth saving and `message` says why.
    pub save: bool,
    /// "<stem> (reduced).pdf".
    pub suggested_name: String,
    pub folder: Option<String>,
    /// Why there is nothing to save, or that the target couldn't be reached ("Couldn't get it
    /// under 1.0 MB: the smallest copy is 1.4 MB.").
    pub message: Option<String>,
    pub original_bytes: u64,
    /// The copy's size, when there is one.
    pub achieved_bytes: u64,
    pub target_bytes: u64,
    /// Whether the copy fits the target.
    pub reached: bool,
    /// The JPEG quality (1–100) and image resolution (ppi) the copy was made with.
    pub jpeg_quality: u8,
    pub image_ppi: f64,
    /// Optimizations run (at most 7).
    pub attempts: u32,
}

/// A quick estimate of an optimized copy's size ([`Engine::estimate_optimized_size`]).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SizeEstimate {
    pub original_bytes: u64,
    pub estimated_bytes: u64,
    /// The whole document was optimized (else pages of it were, and the ratio applied).
    pub exact: bool,
}

/// A space audit row (Description / Bytes / Percentage).
#[derive(Clone, Debug, uniffi::Record)]
pub struct SpaceRow {
    pub label: String,
    pub bytes: u64,
    pub percent: f64,
}

#[uniffi::export]
impl Engine {
    /// Reduce File Size (`reduce`, Acrobat's defaults) or the PDF Optimizer, in the background.
    pub fn start_optimize(&self, document: u64, options: OptimizeOptions, reduce: bool) -> Result<u64, BridgeError> {
        let (settings, discard) = if reduce { (Settings::default(), Vec::new()) } else { settings_in(&options) };
        let opt_job = self.lock()?.optimize_job(doc(document), &settings, &discard)?;
        let (id, j) = new_job(stage_label(OptimizeStage::Discarding), 0)?;
        spawn("maestro-optimize", j, move |job| {
            let result = opt_job.run(|stage| {
                job.set(|s| {
                    if !s.cancelling {
                        s.label = stage_label(stage);
                    }
                    s.fraction = stage.fraction();
                });
                !job.cancelled()
            });
            let cancelled = matches!(result, Err(EditError::Cancelled));
            if let Ok(mut r) = job.result.lock() {
                *r = JobResult::Optimized { doc: doc(document), reduce, result, target: None };
            }
            job.finish(cancelled.then(|| "Optimization cancelled".to_string()), cancelled);
        });
        Ok(id)
    }

    /// Once an optimization has finished: whether to save the copy, and under what name. A
    /// Reduce File Size copy that isn't smaller isn't saved.
    pub fn optimize_outcome(&self, job_id: u64) -> Result<OptimizeOutcome, BridgeError> {
        let j = job(job_id)?;
        let r = j.result.lock().map_err(|_| BridgeError::Internal)?;
        let JobResult::Optimized { doc: id, reduce, result, .. } = &*r else { return Err(edit_err("That task has no optimized copy.")) };
        let (before, name, folder) = {
            let session = self.lock()?;
            let d = session.get(*id).ok_or(BridgeError::NoDocument)?;
            let folder = d.path.as_ref().and_then(|p| std::path::Path::new(p).parent()).map(|p| p.to_string_lossy().into_owned());
            (d.bytes.len(), format!("{} ({}).pdf", stem(&d.name), if *reduce { "reduced" } else { "optimized" }), folder)
        };
        match result {
            Err(EditError::Cancelled) => Ok(OptimizeOutcome { save: false, suggested_name: name, folder, message: Some("Optimization cancelled".into()) }),
            Err(e) => Ok(OptimizeOutcome { save: false, suggested_name: name, folder, message: Some(format!("Couldn't optimize the file: {e}")) }),
            Ok((bytes, _)) if *reduce && bytes.len() >= before => Ok(OptimizeOutcome {
                save: false,
                suggested_name: name,
                folder,
                message: Some(format!("This file is already as small as it can be made ({}). No copy was saved.", human_size(before as u64))),
            }),
            Ok(_) => Ok(OptimizeOutcome { save: true, suggested_name: name, folder, message: None }),
        }
    }

    /// Reduce to a size: the finest copy of the document under `target_bytes`, searching JPEG
    /// quality and image resolution together (at most 7 optimizations: the finest, the coarsest,
    /// then a binary search), from `options` for everything else, in the background like
    /// [`Engine::start_optimize`]. Poll it as any job; then [`Engine::target_size_outcome`], and
    /// [`Engine::save_optimized`] to write the copy.
    pub fn start_target_size(&self, document: u64, options: OptimizeOptions, target_bytes: u64) -> Result<u64, BridgeError> {
        let (settings, discard) = settings_in(&options);
        let search = self.lock()?.target_size_job(doc(document), &settings, &discard, target_bytes)?;
        let (id, j) = new_job(target_label(TargetStage { attempt: 0, attempts: pdfcraft_engine::optimizer::TARGET_ATTEMPTS, stage: OptimizeStage::Discarding }), 0)?;
        spawn("maestro-target-size", j, move |job| {
            let result = search.run(|stage| {
                job.set(|s| {
                    if !s.cancelling {
                        s.label = target_label(stage);
                    }
                    s.fraction = stage.fraction();
                });
                !job.cancelled()
            });
            let cancelled = matches!(result, Err(EditError::Cancelled));
            let (result, target) = match result {
                Ok((copy, found)) => (Ok(copy), Some(found)),
                Err(e) => (Err(e), None),
            };
            if let Ok(mut r) = job.result.lock() {
                *r = JobResult::Optimized { doc: doc(document), reduce: true, result, target };
            }
            job.finish(cancelled.then(|| "Reducing to a size was cancelled".to_string()), cancelled);
        });
        Ok(id)
    }

    /// Once a target-size search has finished: whether to save its copy, its size, and whether it
    /// fits. A copy no smaller than the original isn't saved.
    pub fn target_size_outcome(&self, job_id: u64) -> Result<TargetSizeOutcome, BridgeError> {
        let j = job(job_id)?;
        let r = j.result.lock().map_err(|_| BridgeError::Internal)?;
        let JobResult::Optimized { doc: id, result, target, .. } = &*r else { return Err(edit_err("That task has no reduced copy.")) };
        let (before, name, folder) = {
            let session = self.lock()?;
            let d = session.get(*id).ok_or(BridgeError::NoDocument)?;
            let folder = d.path.as_ref().and_then(|p| std::path::Path::new(p).parent()).map(|p| p.to_string_lossy().into_owned());
            (d.bytes.len() as u64, format!("{} (reduced).pdf", stem(&d.name)), folder)
        };
        let mut out = TargetSizeOutcome {
            save: false,
            suggested_name: name,
            folder,
            message: None,
            original_bytes: before,
            achieved_bytes: 0,
            target_bytes: target.map_or(0, |t| t.budget),
            reached: false,
            jpeg_quality: target.map_or(0, |t| t.quality),
            image_ppi: target.map_or(0.0, |t| t.ppi),
            attempts: target.map_or(0, |t| u32_of(t.attempts)),
        };
        match result {
            Err(EditError::Cancelled) => out.message = Some("Reducing to a size was cancelled".into()),
            Err(e) => out.message = Some(format!("Couldn't reduce the file: {e}")),
            Ok((bytes, _)) => {
                let after = bytes.len() as u64;
                out.achieved_bytes = after;
                out.reached = target.is_some_and(|t| t.reached);
                if after >= before {
                    out.message = Some(format!("This file is already as small as it can be made ({}). No copy was saved.", human_size(before)));
                } else {
                    out.save = true;
                    if !out.reached {
                        out.message = Some(format!(
                            "Couldn't get it under {}: the smallest copy is {}.",
                            human_size(out.target_bytes),
                            human_size(after)
                        ));
                    }
                }
            }
        }
        Ok(out)
    }

    /// How large the document would be optimized with `options` (Reduce File Size's choices with
    /// `reduce`), for a before-and-after preview: exact for a document of up to 32 MB or 8 pages,
    /// else from 8 of its pages. Runs an optimization of those pages, so call it off the main
    /// thread.
    pub fn estimate_optimized_size(&self, document: u64, options: OptimizeOptions, reduce: bool) -> Result<SizeEstimate, BridgeError> {
        let (settings, discard) = if reduce { (Settings::default(), Vec::new()) } else { settings_in(&options) };
        let session = self.lock()?;
        let original = session.get(doc(document)).ok_or(BridgeError::NoDocument)?.bytes.len() as u64;
        let (estimated, exact) = session.estimate_optimized_size(doc(document), &settings, &discard)?;
        Ok(SizeEstimate { original_bytes: original, estimated_bytes: estimated, exact })
    }

    /// Write a finished optimization's copy to `path`; returns the toast ("Saved …: 2.1 MB →
    /// 900 KB (57% smaller)…"). The job is forgotten.
    pub fn save_optimized(&self, job_id: u64, path: String) -> Result<String, BridgeError> {
        let result = take_result(job_id)?;
        let JobResult::Optimized { doc: id, reduce, result, .. } = result else { return Err(edit_err("That task has no optimized copy.")) };
        let (bytes, report) = result?;
        let before = self.lock()?.get(id).map(|d| d.bytes.len()).ok_or(BridgeError::NoDocument)?;
        crate::document::replace_file(path.as_ref(), bytes.as_slice()).map_err(|e| io(format!("Couldn't write {path}: {e}")))?;
        let after = bytes.len();
        let detail = if reduce { String::new() } else { optimize_detail(&report) };
        let (b, a) = (human_size(before as u64), human_size(after as u64));
        Ok(if after < before {
            let pct = 100.0 * (1.0 - after as f64 / before.max(1) as f64);
            format!("Saved {path}: {b} → {a} ({pct:.0}% smaller){detail}")
        } else {
            format!("Saved {path}: {b} → {a} (not smaller){detail}")
        })
    }

    /// Audit Space Usage / Properties ▸ Space Audit: what takes up the space, by kind.
    pub fn space_audit(&self, document: u64) -> Result<Vec<SpaceRow>, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            Ok(d.audit_space()
                .into_iter()
                .filter(|r| r.bytes > 0)
                .map(|r| SpaceRow {
                    label: if r.category == pdfcraft_engine::optimize::SpaceCategory::Patterns {
                        "Patterns (graphics objects)".into()
                    } else {
                        r.category.label().into()
                    },
                    bytes: r.bytes,
                    percent: r.percent,
                })
                .collect())
        })
    }
}

// MARK: - OCR (Recognize text, multiple files, Correct recognized text)

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OcrEngineKind {
    Auto,
    Ocrs,
    Tesseract,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OcrStrategyKind {
    PrimaryOnly,
    ConfidenceWeighted,
    RoverVote,
}

/// The Recognize Text dialog's choices (upstream `OcrDraft`).
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrOptions {
    pub language: String,
    pub dpi: u32,
    pub text_pages: bool,
    pub engine: OcrEngineKind,
    pub strategy: OcrStrategyKind,
    pub editable: bool,
    pub auto_rotate: bool,
    pub deskew: bool,
    pub denoise: bool,
    pub binarize: bool,
    pub skip_text_files: bool,
    pub skip_text_pages: bool,
    pub force_ocr: bool,
}

fn engine_in(e: OcrEngineKind) -> EngineChoice {
    match e {
        OcrEngineKind::Auto => EngineChoice::Auto,
        OcrEngineKind::Ocrs => EngineChoice::Ocrs,
        OcrEngineKind::Tesseract => EngineChoice::Tesseract,
    }
}

fn ocr_settings(o: &OcrOptions) -> OcrSettings {
    OcrSettings {
        dpi: o.dpi.clamp(72, 600) as f32,
        language: o.language.clone(),
        engine: engine_in(o.engine),
        strategy: match o.strategy {
            OcrStrategyKind::PrimaryOnly => MergeStrategy::PrimaryOnly,
            OcrStrategyKind::ConfidenceWeighted => MergeStrategy::ConfidenceWeighted,
            OcrStrategyKind::RoverVote => MergeStrategy::RoverVote,
        },
        auto_rotate: o.auto_rotate,
        deskew: o.deskew,
        denoise: o.denoise,
        binarize: o.binarize,
        output_mode: if o.editable { OutputMode::EditableText } else { OutputMode::Searchable },
        skip_text_files: o.skip_text_files,
        skip_text_pages: o.skip_text_pages && !o.text_pages,
        force_ocr: o.force_ocr,
        ..Default::default()
    }
}

/// The dialog's defaults (upstream `OcrDraft::default`).
#[uniffi::export]
pub fn ocr_defaults() -> OcrOptions {
    OcrOptions {
        language: "auto".into(),
        dpi: 300,
        text_pages: false,
        engine: OcrEngineKind::Ocrs,
        strategy: OcrStrategyKind::PrimaryOnly,
        editable: false,
        auto_rotate: false,
        deskew: false,
        denoise: false,
        binarize: false,
        skip_text_files: false,
        skip_text_pages: true,
        force_ocr: false,
    }
}

/// "Document language": (code, name).
#[uniffi::export]
pub fn ocr_languages() -> Vec<NamedChoice> {
    pdfcraft_engine::ocr::LANGUAGES.iter().map(|(c, n)| NamedChoice { id: (*c).into(), label: (*n).into() }).collect()
}

/// Why the engine can't run, if it can't (Recognize text is disabled then).
#[uniffi::export]
pub fn ocr_unavailable_reason(engine: OcrEngineKind) -> Option<String> {
    crate::platform_ocr::unavailable_reason(engine_in(engine)).map(|why| match engine {
        OcrEngineKind::Tesseract => why,
        _ => "Apple Vision text recognition isn't available on this Mac.".into(),
    })
}

/// A recognized word for Correct recognized text, in page view space.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrWordInfo {
    pub text: String,
    /// 0–100, or -1 when the engine reported none.
    pub confidence: f32,
    /// [x0, y0, x1, y1] view space (points, y down).
    pub rect: Vec<f32>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrPageInfo {
    pub page: u32,
    pub skipped: Option<String>,
    pub words: Vec<OcrWordInfo>,
}

/// A reviewer's change to a word: new text, or removed.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrCorrection {
    /// Index into the review's pages.
    pub page: u32,
    pub word: u32,
    /// `None` removes the word.
    pub text: Option<String>,
}

/// What a finished recognition did.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrOutcome {
    pub message: String,
    pub summary: Option<DocumentSummary>,
    /// Editable text: the result waits for review (Correct recognized text) and its Accept.
    pub review: bool,
    pub failed: bool,
}

fn ocr_message(found: &[OcrPage], words: usize) -> String {
    let read = found.iter().filter(|p| p.skipped.is_none()).count();
    let skipped = found.len() - read;
    let words_part = plural(words, "Recognized 1 word", "Recognized {n} words");
    let pages_part = plural(read, "1 page", "{n} pages");
    let mut msg = format!("{words_part} on {pages_part}");
    if skipped > 0 {
        msg.push_str(&plural(skipped, "; 1 page already had text", "; {n} pages already had text"));
    }
    for note in found.iter().flat_map(|p| p.notes.iter()) {
        msg.push_str("; ");
        msg.push_str(note);
    }
    msg
}

fn word_rect(w: &pdfcraft_engine::ocr::PlacedWord, info: &pdfcraft_render::PageInfo) -> Vec<f32> {
    let pts = [w.origin, [w.origin[0] + w.across[0], w.origin[1] + w.across[1]], [w.origin[0] + w.up[0], w.origin[1] + w.up[1]], [
        w.origin[0] + w.across[0] + w.up[0],
        w.origin[1] + w.across[1] + w.up[1],
    ]];
    let v: Vec<[f32; 2]> = pts.iter().map(|p| info.user_to_view(p[0] as f32, p[1] as f32)).collect();
    let xs = v.iter().map(|p| p[0]);
    let ys = v.iter().map(|p| p[1]);
    vec![xs.clone().fold(f32::INFINITY, f32::min), ys.clone().fold(f32::INFINITY, f32::min), xs.fold(f32::NEG_INFINITY, f32::max), ys.fold(f32::NEG_INFINITY, f32::max)]
}

#[uniffi::export]
impl Engine {
    /// Recognize text on `pages` (0-based; empty = all), in the background.
    pub fn start_ocr(&self, document: u64, pages: Vec<u32>, options: OcrOptions) -> Result<u64, BridgeError> {
        let settings = ocr_settings(&options);
        let pages: Vec<usize> = pages.iter().map(|p| usize_of(*p)).collect();
        let ocr_job = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            if let Some(why) = &d.read_only_reason {
                return Err(edit_err(why.clone()));
            }
            session.ocr_job(doc(document), &pages, settings.clone()).ok_or_else(|| edit_err("the document could not be read"))?
        };
        let guard = ocr_job.guard.clone();
        let total = ocr_job.pages.len();
        let (id, j) = new_job(format!("Recognizing text… page 1 of {}", total.max(1)), total)?;
        spawn("maestro-ocr", j, move |job| {
            let result = crate::platform_ocr::recognizers(&settings).map(|r| {
                ocr_job.run(&r, |done, total| {
                    job.set(|s| {
                        s.done = u32_of(done);
                        s.total = u32_of(total);
                        s.fraction = if total == 0 { 1.0 } else { done as f32 / total as f32 };
                        if !s.cancelling {
                            s.label = format!("Recognizing text… page {} of {}", (done + 1).min(total.max(1)), total.max(1));
                        }
                    });
                    !job.cancelled()
                })
            });
            let failed = result.is_err();
            let message = result.as_ref().err().map(|e| format!("Recognize text failed: {e}"));
            if let Ok(mut r) = job.result.lock() {
                *r = JobResult::Ocr { doc: doc(document), guard, editable: settings.output_mode == OutputMode::EditableText, result };
            }
            job.finish(message, failed);
        });
        Ok(id)
    }

    /// Once recognition has finished: apply the words as an invisible text layer (one undoable
    /// step), unless the document changed meanwhile. An Editable text run is kept for review.
    pub fn finish_ocr(&self, job_id: u64) -> Result<OcrOutcome, BridgeError> {
        let j = job(job_id)?;
        let r = j.result.lock().map_err(|_| BridgeError::Internal)?;
        let JobResult::Ocr { doc: id, guard, editable, result } = &*r else { return Err(edit_err("That task has no recognized text.")) };
        let found = match result {
            Ok(f) => f.clone(),
            Err(e) => {
                let message = format!("Recognize text failed: {e}");
                drop(r);
                drop_job(job_id);
                return Ok(OcrOutcome { message, summary: None, review: false, failed: true });
            }
        };
        if *editable {
            return Ok(OcrOutcome {
                message: "Review the recognition, then Accept to write the editable document".into(),
                summary: None,
                review: true,
                failed: false,
            });
        }
        let (id, guard) = (*id, guard.clone());
        drop(r);
        drop_job(job_id);
        let applied = self.lock()?.apply_ocr_checked(id, &found, &guard);
        match applied {
            Ok(words) => Ok(OcrOutcome { message: ocr_message(&found, words), summary: Some(self.summary_of(id.0)?), review: false, failed: false }),
            Err(e) => Ok(OcrOutcome { message: e, summary: None, review: false, failed: true }),
        }
    }

    /// Correct recognized text: the pages and words a finished run read (view space).
    pub fn ocr_review(&self, job_id: u64) -> Result<Vec<OcrPageInfo>, BridgeError> {
        let j = job(job_id)?;
        let r = j.result.lock().map_err(|_| BridgeError::Internal)?;
        let JobResult::Ocr { doc: id, result: Ok(found), .. } = &*r else { return Err(edit_err("That task has no recognized text.")) };
        let session = self.lock()?;
        let d = session.get(*id).ok_or(BridgeError::NoDocument)?;
        Ok(found
            .iter()
            .map(|p| OcrPageInfo {
                page: u32_of(p.page),
                skipped: p.skipped.clone(),
                words: match d.info.pages.get(p.page) {
                    Some(info) => p
                        .words
                        .iter()
                        .map(|w| OcrWordInfo { text: w.text.clone(), confidence: w.confidence.unwrap_or(-1.0), rect: word_rect(w, info) })
                        .collect(),
                    None => Vec::new(),
                },
            })
            .collect())
    }

    /// Accept the reviewed recognition with `corrections`. Searchable: applied to the document
    /// (one undoable step). Editable text: the new document is written to `editable_path`.
    pub fn accept_ocr_review(&self, job_id: u64, corrections: Vec<OcrCorrection>, editable_path: Option<String>) -> Result<OcrOutcome, BridgeError> {
        let result = take_result(job_id)?;
        let JobResult::Ocr { doc: id, guard, editable, result } = result else { return Err(edit_err("That task has no recognized text.")) };
        let mut found = result.map_err(edit_err)?;
        let mut removed: Vec<(usize, usize)> = Vec::new();
        for c in &corrections {
            let (p, w) = (usize_of(c.page), usize_of(c.word));
            match (&c.text, found.get_mut(p).and_then(|page| page.words.get_mut(w))) {
                (Some(text), Some(word)) => word.text = text.clone(),
                (None, Some(_)) => removed.push((p, w)),
                _ => {}
            }
        }
        removed.sort_unstable();
        for (p, w) in removed.into_iter().rev() {
            if let Some(page) = found.get_mut(p)
                && w < page.words.len()
            {
                page.words.remove(w);
            }
        }
        let words: usize = found.iter().map(|p| p.words.len()).sum();
        if editable {
            let path = editable_path.ok_or_else(|| edit_err("Choose where to save the editable document."))?;
            let bytes = {
                let session = self.lock()?;
                if let Some(why) = session.stale_reason(&guard) {
                    return Err(edit_err(why));
                }
                session.editable_ocr_bytes(id, &found).map_err(edit_err)?
            };
            crate::document::replace_file(path.as_ref(), bytes.as_slice()).map_err(|e| io(format!("Couldn't write {path}: {e}")))?;
            let name = std::path::Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or(path);
            return Ok(OcrOutcome { message: format!("Wrote {name}"), summary: None, review: false, failed: false });
        }
        let applied = self.lock()?.apply_ocr_checked(id, &found, &guard);
        match applied {
            Ok(n) => Ok(OcrOutcome {
                message: format!("Recognized text applied ({n} words, one undoable step)"),
                summary: Some(self.summary_of(id.0)?),
                review: false,
                failed: false,
            }),
            Err(e) => Ok(OcrOutcome { message: format!("{e} ({words} words were not applied)"), summary: None, review: false, failed: true }),
        }
    }

    /// The name an editable OCR document is saved as ("<stem>_ocr.pdf").
    pub fn ocr_editable_name(&self, document: u64) -> Result<String, BridgeError> {
        self.convert_protect_with_doc(document, |d| Ok(format!("{}_ocr.pdf", stem(&d.name))))
    }
}

/// Recognize text in multiple files: the searchable copies go into `folder` under the source
/// names. Refused before anything is read when two names collide or a target exists.
#[uniffi::export]
pub fn start_ocr_batch(paths: Vec<String>, options: OcrOptions, folder: String) -> Result<u64, BridgeError> {
    let settings = ocr_settings(&options);
    let names: Vec<String> =
        paths.iter().map(|p| std::path::Path::new(p).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.clone())).collect();
    let twice = pdfcraft_engine::ocr::duplicate_output_names(names.iter().map(String::as_str));
    if !twice.is_empty() {
        return Err(edit_err(format!(
            "Several files have the same name, so their results would overwrite each other; nothing was written: {}",
            twice.join(", ")
        )));
    }
    let dir = std::path::PathBuf::from(&folder);
    let hits: Vec<String> =
        names.iter().filter(|n| dir.join(n).exists()).map(|n| dir.join(n).to_string_lossy().into_owned()).take(5).collect();
    if !hits.is_empty() {
        return Err(edit_err(format!("The output folder already holds files of these names; nothing was written: {}", hits.join(", "))));
    }
    let recognizers = crate::platform_ocr::recognizers(&settings).map_err(edit_err)?;
    let total = paths.len();
    let (id, j) = new_job(format!("Recognizing text… file 1 of {}", total.max(1)), total)?;
    spawn("maestro-ocr-files", j, move |job| {
        let (mut ok, mut skipped, mut words, mut failed, mut notes) = (0usize, 0usize, 0usize, Vec::new(), Vec::new());
        let mut not_run = None;
        for (i, (path, name)) in paths.iter().zip(names.iter()).enumerate() {
            if job.cancelled() {
                not_run = Some(total - i);
                break;
            }
            job.set(|s| {
                s.done = u32_of(i);
                s.fraction = i as f32 / total.max(1) as f32;
                if !s.cancelling {
                    s.label = format!("Recognizing text… file {} of {}", i + 1, total.max(1));
                }
            });
            let bytes = match std::fs::read(path) {
                Ok(b) => b,
                Err(e) => {
                    failed.push(format!("{name}: {e}"));
                    continue;
                }
            };
            match pdfcraft_engine::ocr::recognize_file(name, Arc::new(bytes), None, settings.clone(), &recognizers, |_, _| true) {
                Ok(res) if res.skipped() => skipped += 1,
                Ok(res) => match crate::document::replace_file(&dir.join(name), res.bytes.as_slice()) {
                    Ok(()) => {
                        ok += 1;
                        words += res.words();
                        if let Some((count, pages)) = pdfcraft_engine::ocr::low_confidence_pages(&res.pages, settings.low_confidence_threshold) {
                            let list = pages.iter().map(|p| p.to_string()).collect::<Vec<_>>().join(", ");
                            notes.push(format!("{name}: {count} low-confidence word(s) on pages {list}"));
                        }
                    }
                    Err(e) => failed.push(format!("{name}: {e}")),
                },
                Err(e) => failed.push(format!("{name}: {e}")),
            }
        }
        let mut msg = if ok == 1 { format!("Recognized {words} words in 1 file") } else { format!("Recognized {words} words in {ok} files") };
        if skipped > 0 {
            msg.push_str(&format!("; {skipped} files already had text"));
        }
        if !failed.is_empty() {
            msg.push_str(&format!("; failed: {}", failed.join("; ")));
        }
        if let Some(rest) = not_run {
            msg.push_str(&format!("; cancelled — {rest} files were not run"));
        }
        for note in &notes {
            msg.push_str("; ");
            msg.push_str(note);
        }
        job.finish(Some(msg), false);
    });
    Ok(id)
}

// MARK: - Enhance scanned file

fn scan_summary(r: &ScanCleanReport) -> String {
    let mut out = if r.pages.is_empty() {
        "No scanned pages were cleaned up.".to_string()
    } else {
        plural(r.pages.len(), "Cleaned up the scan on {n} page.", "Cleaned up the scans on {n} pages.")
    };
    if !r.not_scanned.is_empty() {
        out.push(' ');
        out.push_str(&plural(r.not_scanned.len(), "{n} page is not a scan.", "{n} pages are not scans."));
    }
    if let Some(first) = r.skipped.first() {
        let page = first.pages.first().map_or_else(String::new, |p| (p + 1).to_string());
        out.push(' ');
        out.push_str(
            &plural(r.skipped.len(), "{n} image was left as it was (page {p}: {why}).", "{n} images were left as they were (page {p}: {why}, …).")
                .replace("{p}", &page)
                .replace("{why}", &first.reason),
        );
    }
    out
}

#[uniffi::export]
impl Engine {
    /// Enhance Scanned File, in the background: `level` 0–100 background removal.
    pub fn start_scan_clean(&self, document: u64, pages: Vec<u32>, level: u8, edge_shadows: bool, despeckle: bool) -> Result<u64, BridgeError> {
        let settings = ScanCleanSettings { level: level.min(pdfcraft_engine::camera_clean::MAX_LEVEL), edge_shadows, despeckle };
        if !settings.changes_something() {
            return Err(edit_err("Choose a filter."));
        }
        let pages: Vec<usize> = pages.iter().map(|p| usize_of(*p)).collect();
        let sc_job = self.lock()?.scan_clean_job(doc(document), &pages, settings)?;
        let total = sc_job.total();
        let (id, j) = new_job(format!("Enhancing scans… image 1 of {}", total.max(1)), total)?;
        spawn("maestro-scan-clean", j, move |job| {
            let result = sc_job.run(|done, total| {
                job.set(|s| {
                    s.done = u32_of(done);
                    s.total = u32_of(total);
                    s.fraction = if total == 0 { 1.0 } else { done.min(total) as f32 / total as f32 };
                    if !s.cancelling {
                        s.label = format!("Enhancing scans… image {} of {}", (done + 1).min(total.max(1)), total.max(1));
                    }
                });
                !job.cancelled()
            });
            let cancelled = matches!(result, Err(EditError::Cancelled));
            if let Ok(mut r) = job.result.lock() {
                *r = JobResult::ScanClean { doc: doc(document), result };
            }
            job.finish(cancelled.then(|| "Enhancing the scanned pages was cancelled".to_string()), cancelled);
        });
        Ok(id)
    }

    /// Apply a finished clean-up (one undoable step); returns the summary toast and the doc.
    pub fn finish_scan_clean(&self, job_id: u64) -> Result<OcrOutcome, BridgeError> {
        let result = take_result(job_id)?;
        let JobResult::ScanClean { doc: id, result } = result else { return Err(edit_err("That task cleaned no scans.")) };
        let applied = result.and_then(|cleaned| self.lock().map_err(|_| EditError::Invalid("busy".into()))?.apply_scan_clean(id, cleaned));
        match applied {
            Ok(report) => Ok(OcrOutcome { message: scan_summary(&report), summary: Some(self.summary_of(id.0)?), review: false, failed: false }),
            Err(EditError::Cancelled) => {
                Ok(OcrOutcome { message: "Enhancing the scanned pages was cancelled".into(), summary: None, review: false, failed: true })
            }
            Err(e) => Ok(OcrOutcome { message: e.to_string(), summary: None, review: false, failed: true }),
        }
    }
}

// MARK: - Enhance camera image

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CameraLook {
    Original,
    Colour,
    Greyscale,
    BlackWhite,
}

fn look_in(l: CameraLook) -> pdfcraft_engine::camera_clean::Look {
    use pdfcraft_engine::camera_clean::Look;
    match l {
        CameraLook::Original => Look::Original,
        CameraLook::Colour => Look::Colour,
        CameraLook::Greyscale => Look::Greyscale,
        CameraLook::BlackWhite => Look::BlackWhite,
    }
}

/// A page just enhanced (upstream `CameraDone`): what re-enhancing at another level needs.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CameraState {
    pub page: u32,
    /// The corners it was straightened from, PDF user space, 8 numbers.
    pub corners: Vec<f64>,
    pub applied_look: CameraLook,
    pub applied_level: u8,
    /// Quarter turns made since, in degrees (clockwise positive).
    pub turns: i64,
    /// Undo steps the enhancement and turns took.
    pub steps: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct CameraResult {
    pub summary: DocumentSummary,
    pub state: CameraState,
}

fn corners_of(v: &[f64]) -> Option<[[f64; 2]; 4]> {
    match v {
        [a, b, c, d, e, f, g, h] => Some([[*a, *b], [*c, *d], [*e, *f], [*g, *h]]),
        _ => None,
    }
}

#[uniffi::export]
impl Engine {
    /// The photographed document's corners on `page` in view space (8 numbers: top-left,
    /// top-right, bottom-right, bottom-left), or inset 5% when its edges can't be found.
    pub fn camera_corners(&self, document: u64, page: u32) -> Result<Vec<f32>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let info = d.info.pages.get(usize_of(page)).ok_or_else(|| edit_err("there is no such page"))?.clone();
        Ok(match session.detect_camera_corners(doc(document), usize_of(page)) {
            Some(found) => found.iter().flat_map(|[x, y]| info.user_to_view(*x as f32, *y as f32)).collect(),
            None => {
                let (w, h) = (info.width, info.height);
                let (dx, dy) = (w * 0.05, h * 0.05);
                vec![dx, dy, w - dx, dy, w - dx, h - dy, dx, h - dy]
            }
        })
    }

    /// Enhance page: straighten what the view-space `corners` enclose, at Colour, level 50.
    pub fn camera_enhance(&self, document: u64, page: u32, corners: Vec<f32>) -> Result<CameraResult, BridgeError> {
        let p = usize_of(page);
        let user: Vec<f64> = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let info = d.info.pages.get(p).ok_or_else(|| edit_err("there is no such page"))?;
            corners.chunks_exact(2).map(|c| info.view_to_user(c[0], c[1])).flat_map(|[u, v]| [u as f64, v as f64]).collect()
        };
        let quad = corners_of(&user).ok_or_else(|| edit_err("four corners are needed"))?;
        self.lock()?.enhance_camera_page_at(doc(document), p, quad, look_in(CameraLook::Colour), 50)?;
        Ok(CameraResult {
            summary: self.summary_of(document)?,
            state: CameraState { page, corners: user, applied_look: CameraLook::Colour, applied_level: 50, turns: 0, steps: 1 },
        })
    }

    /// Turn the enhanced page a quarter (one undoable step, counted in the state).
    pub fn camera_rotate(&self, document: u64, state: CameraState, clockwise: bool) -> Result<CameraResult, BridgeError> {
        let degrees: i64 = if clockwise { 90 } else { -90 };
        let summary = self.convert_protect_apply_edit(document, Edit::RotatePages { pages: vec![usize_of(state.page)], degrees })?;
        Ok(CameraResult { summary, state: CameraState { turns: state.turns + degrees, steps: state.steps.saturating_add(1), ..state } })
    }

    /// The clean-up slider or look changed: undo the enhancement (and the turns since) and
    /// enhance again from the photo, turning it as before. When another edit came in between,
    /// nothing changes and the state's applied look stays (upstream `camera_level`).
    pub fn camera_relevel(&self, document: u64, state: CameraState, look: CameraLook, level: u8) -> Result<CameraResult, BridgeError> {
        let id = doc(document);
        let quad = corners_of(&state.corners).ok_or_else(|| edit_err("four corners are needed"))?;
        let steps = usize_of(state.steps);
        let ours = |s: &Session, k: usize| {
            let label = s.get(id).and_then(|d| d.can_undo().map(str::to_owned));
            let want = if k + 1 == steps { "Enhance camera image" } else { "Rotate page" };
            label.as_deref() == Some(want)
        };
        let outcome = {
            let mut s = self.lock()?;
            let mut undone = 0;
            while undone < steps && ours(&s, undone) && s.undo(id).is_ok() {
                undone += 1;
            }
            if undone < steps {
                for _ in 0..undone {
                    if s.redo(id).is_err() {
                        break;
                    }
                }
                None
            } else {
                let level = level.min(pdfcraft_engine::camera_clean::MAX_LEVEL);
                let r = s.enhance_camera_page_at(id, usize_of(state.page), quad, look_in(look), level).and_then(|()| {
                    let turn = state.turns.rem_euclid(360);
                    if turn == 0 { Ok(1u32) } else { s.apply(id, Edit::RotatePages { pages: vec![usize_of(state.page)], degrees: turn }).map(|()| 2) }
                });
                Some(r)
            }
        };
        let summary = self.summary_of(document)?;
        match outcome {
            None => Ok(CameraResult { summary, state }),
            Some(Ok(steps)) => Ok(CameraResult { summary, state: CameraState { applied_look: look, applied_level: level, steps, ..state } }),
            Some(Err(e)) => Err(edit_err(format!("Enhance camera image failed: {e}"))),
        }
    }
}

// MARK: - Standards ▸ PDF/A

#[derive(Clone, Debug, uniffi::Record)]
pub struct PdfaDeclared {
    /// "PDF/A-2b, PDF/UA-1" or "none".
    pub shown: String,
    pub has_pdfa: bool,
    pub output_intents: Vec<String>,
    /// The removal's button label (as Undo names it).
    pub remove_label: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PdfaIssue {
    pub text: String,
    pub clause: String,
    pub fixable: bool,
}

fn level(part: u8) -> pdfcraft_engine::pdfa::Level {
    if part == 3 { pdfcraft_engine::pdfa::Level::A3b } else { pdfcraft_engine::pdfa::Level::A2b }
}

#[uniffi::export]
impl Engine {
    pub fn pdfa_declared(&self, document: u64) -> Result<PdfaDeclared, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            let declared = d.standards();
            let mut standards: Vec<String> = declared.pdfa.iter().map(|(p, c)| format!("PDF/A-{p}{}", c.to_lowercase())).collect();
            standards.extend(declared.pdfua.map(|p| format!("PDF/UA-{p}")));
            let removal = Edit::RemoveStandardId { standard: pdfcraft_engine::Standard::PdfA };
            Ok(PdfaDeclared {
                shown: if standards.is_empty() { "none".into() } else { standards.join(", ") },
                has_pdfa: declared.pdfa.is_some(),
                output_intents: declared.output_intents.clone(),
                remove_label: removal.label().as_str().to_string(),
            })
        })
    }

    /// Verify against PDF/A-2b (`part` 2) or 3b (3).
    pub fn pdfa_verify(&self, document: u64, part: u8) -> Result<Vec<PdfaIssue>, BridgeError> {
        self.convert_protect_with_doc(document, |d| {
            Ok(d.pdfa_verify(level(part))
                .into_iter()
                .map(|i| {
                    let page = i.page.map(|p| format!(" (page {})", p + 1)).unwrap_or_default();
                    PdfaIssue { text: format!("{}{page}", i.said(&pdfcraft_engine::pdfa::in_english)), clause: i.clause.to_string(), fixable: i.fixable }
                })
                .collect())
        })
    }

    /// Save as PDF/A: fix what can be fixed (one undoable step).
    pub fn pdfa_convert(&self, document: u64, part: u8) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::ConvertPdfA { level: level(part) })
    }

    pub fn pdfa_remove_id(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.convert_protect_apply_edit(document, Edit::RemoveStandardId { standard: pdfcraft_engine::Standard::PdfA })
    }
}

/// The level's label ("PDF/A-2b").
#[uniffi::export]
pub fn pdfa_level_label(part: u8) -> String {
    level(part).label().to_string()
}

// MARK: - Actions ▸ Optimize scanned documents

#[derive(Clone, Debug, uniffi::Record)]
pub struct ActionInfo {
    pub name: String,
    pub description: String,
    pub steps: Vec<String>,
}

/// the upstream app's built-in actions, in the wizard's order.
#[uniffi::export]
pub fn scan_builtin_actions() -> Vec<ActionInfo> {
    pdfcraft_engine::actions::builtin()
        .into_iter()
        .map(|a| ActionInfo {
            name: a.name.clone(),
            description: a.description.clone(),
            steps: a
                .steps
                .iter()
                .map(|s| {
                    let arg = s.arg().filter(|x| !x.is_empty()).map(|x| format!(": {x}")).unwrap_or_default();
                    format!("{}{arg}", s.label())
                })
                .collect(),
        })
        .collect()
}

pub(super) fn free_name(dir: &std::path::Path, name: &str) -> Option<std::path::PathBuf> {
    let source = std::path::Path::new(name);
    let filename = source.file_name()?;
    let stem = source.file_stem().unwrap_or(filename).to_string_lossy().into_owned();
    (1..=10_000).find_map(|n| {
        let path = if n == 1 {
            dir.join(filename)
        } else {
            match source.extension() {
                Some(ext) => dir.join(format!("{stem} ({n}).{}", ext.to_string_lossy())),
                None => dir.join(format!("{stem} ({n})")),
            }
        };
        (!path.exists()).then_some(path)
    })
}

/// Run a built-in action on files, writing the results into `folder` (never over a file).
#[uniffi::export]
pub fn start_action(name: String, paths: Vec<String>, folder: String) -> Result<u64, BridgeError> {
    let action = pdfcraft_engine::actions::builtin().into_iter().find(|a| a.name == name).ok_or_else(|| edit_err("There is no such action."))?;
    let total = paths.len();
    let (id, j) = new_job(format!("Running action… file 1 of {}", total.max(1)), total)?;
    spawn("maestro-action", j, move |job| {
        let dir = std::path::PathBuf::from(&folder);
        let (mut ok, mut failed) = (0usize, Vec::new());
        for (i, path) in paths.iter().enumerate() {
            job.set(|s| {
                s.done = u32_of(i);
                s.fraction = i as f32 / total.max(1) as f32;
                s.label = format!("Running action… file {} of {}", i + 1, total.max(1));
            });
            let file = std::path::Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.clone());
            let r = std::fs::read(path).map_err(|e| e.to_string()).and_then(|bytes| {
                let out = pdfcraft_engine::actions::run_on(&action, &file, Arc::new(bytes), |_, _| {})?;
                let target = free_name(&dir, &file).ok_or("no free file name")?;
                crate::document::replace_file(&target, out.bytes.as_slice()).map_err(|e| e.to_string())
            });
            match r {
                Ok(()) => ok += 1,
                Err(e) => failed.push(format!("{file}: {e}")),
            }
        }
        let done = if ok == 1 { "1 file done".to_string() } else { format!("{ok} files done") };
        let mut msg = format!("{}: {done}", action.name);
        if !failed.is_empty() {
            msg.push_str(&format!("; failed: {}", failed.join("; ")));
        }
        job.finish(Some(msg), false);
    });
    Ok(id)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    //! The area's records are crate-private (`mod areas` in lib.rs), so the full end-to-end checks live here.
    use std::time::{Duration, Instant};

    use super::*;

    fn fixture() -> String {
        format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
    }

    fn temp_dir(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("maestro-cp-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn wait(engine: &Engine, job: u64) -> JobStatus {
        let start = Instant::now();
        loop {
            let s = engine.job_status(job).unwrap();
            if s.finished {
                return s;
            }
            assert!(start.elapsed() < Duration::from_secs(120), "job timed out: {s:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn look() -> RedactLook {
        RedactLook {
            fill: Some(vec![0.0, 0.0, 0.0]),
            overlay: String::new(),
            font: "helvetica".into(),
            size: 0.0,
            color: vec![1.0, 0.0, 0.0],
            align: 1,
            repeat: false,
            outline: vec![0.89, 0.13, 0.13],
            opacity: 1.0,
            author: "Tester".into(),
        }
    }

    #[test]
    fn protect_drafts_validate_like_pdfcraft() {
        let mut o = protect_defaults();
        assert!(o.viewing);
        assert_eq!(o.algorithm, ProtectAlgorithm::Aes256);
        assert_eq!(protect_problem(o.clone()).as_deref(), Some("Type a password."));
        o.password = "abc".into();
        o.confirm = "abd".into();
        assert_eq!(protect_problem(o.clone()).as_deref(), Some("The passwords don't match."));
        o.confirm = "abc".into();
        assert_eq!(protect_problem(o.clone()), None);
        o.algorithm = ProtectAlgorithm::Rc4128;
        o.password = "pässword".into();
        o.confirm = "pässword".into();
        assert_eq!(protect_problem(o).as_deref(), Some("This compatibility level supports only plain ASCII passwords."));
        assert_eq!(password_strength("abc".into()), PasswordStrength::Weak);
        assert_eq!(password_strength("Abcdefg1".into()), PasswordStrength::Medium);
        assert_eq!(password_strength("Correct-Horse-9".into()), PasswordStrength::Strong);
    }

    #[test]
    fn protect_and_remove_security() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let before = engine.security_info(doc.id).unwrap();
        assert!(!before.secured);
        assert!(before.allows_security_change);
        let mut o = protect_defaults();
        o.password = "secret".into();
        o.confirm = "secret".into();
        let s = engine.protect(doc.id, o).unwrap();
        assert!(s.dirty);
        let after = engine.security_info(doc.id).unwrap();
        assert!(after.secured && after.pending, "{after:?}");
        assert_eq!(after.method, "AES, 256-bit");
        // A mismatched draft is refused, never applied.
        let mut bad = protect_defaults();
        bad.password = "a".into();
        assert!(engine.protect(doc.id, bad).is_err());
        engine.remove_protection(doc.id).unwrap();
    }

    #[test]
    fn redaction_marks_pages_boxes_and_clears() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0);
        engine.redact_pages(doc.id, vec![0, 1], look()).unwrap();
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 2);
        // A box drawn off the text, and one too small to count.
        let w = doc.pages[2].width;
        let drew = engine.redact_drag(doc.id, 2, vec![w - 40.0, 4.0], vec![w - 4.0, 30.0], look()).unwrap();
        assert!(drew.is_some());
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 3);
        assert!(engine.redact_drag(doc.id, 2, vec![10.0, 10.0], vec![11.0, 11.0], look()).unwrap().is_none());
        let s = engine.clear_redactions(doc.id).unwrap();
        assert_eq!(s.undo_label.as_deref(), Some("Remove redaction marks"), "{:?}", s.undo_label);
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0);
    }

    #[test]
    fn redact_text_drag_preview_and_selection_marks() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let (page, line) = (0..doc.pages.len() as u32)
            .find_map(|p| engine.page_text_layout(doc.id, p).ok()?.lines.first().map(|l| (p, l.clone())))
            .expect("the showcase has text");
        let (y, x0, x1) = ((line.y0 + line.y1) / 2.0, line.x0 + 1.0, line.x1 - 1.0);
        // A drag that starts on text previews the lines it would mark, as the release marks them.
        let rects = engine.redact_drag_preview(doc.id, page, vec![x0, y], vec![x1, y]).unwrap();
        assert!(!rects.is_empty() && rects.len() % 4 == 0, "{rects:?}");
        assert!(rects[2] > 0.0 && rects[3] > 0.0);
        // Off the text there is no text preview (the box is drawn instead).
        assert!(engine.redact_drag_preview(doc.id, page, vec![-50.0, -50.0], vec![-10.0, -10.0]).unwrap().is_empty());
        // A selection made first (its quads) is marked by redact.mark.
        let run = engine.text_run(doc.id, page, 0, 3).unwrap();
        assert!(!run.quads.is_empty());
        engine.redact_mark_quads(doc.id, page, run.quads.clone(), look()).unwrap();
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 1);
        // The mark's area, in view space over the selected text, for the hover fill.
        let areas = engine.redaction_hover_areas(doc.id, page).unwrap();
        let mark = areas.iter().find(|a| a.redaction).expect("the mark is listed");
        assert_eq!(mark.rects.len() % 4, 0);
        let first = &run.rects[0];
        let (mx, my) = (mark.rects[0] + mark.rects[2] / 2.0, mark.rects[1] + mark.rects[3] / 2.0);
        assert!(mx >= first.x0 - 2.0 && mx <= first.x1 + 2.0 && my >= first.y0 - 2.0 && my <= first.y1 + 2.0, "{mark:?} {first:?}");
        assert!(engine.redaction_hover_areas(doc.id, 999).unwrap().is_empty());
        assert!(engine.redact_mark_quads(doc.id, page, vec![1.0, 2.0], look()).is_err());
        assert!(engine.redact_mark_quads(doc.id, 999, vec![0.0; 8], look()).is_err());
    }

    #[test]
    fn find_and_redact_marks_every_match_then_applies() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let search = RedactSearch {
            mode: RedactSearchMode::Phrase,
            text: "the".into(),
            words: String::new(),
            case_sensitive: false,
            whole_words: true,
            pattern: "phone".into(),
        };
        let r = engine.redact_search(doc.id, search, look()).unwrap();
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), r.found);
        if r.found > 0 {
            // The engine refuses pages it can't redact safely (the showcase's page 1 has a
            // tiling pattern); then nothing changes and the marks stay.
            match engine.apply_redactions(doc.id) {
                Ok(_) => assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0),
                Err(_) => assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), r.found),
            }
        }
        assert_eq!(redaction_word_count("one\ntwo\n\none\n".into()), 2);
        // Refused or not, Redact as Image takes whatever marks remain.
        if engine.redaction_mark_count(doc.id).unwrap() > 0 {
            let pages = engine.redaction_refused_pages(doc.id).unwrap();
            engine.redact_as_image(doc.id).unwrap();
            assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0);
            for p in pages {
                let text = engine.page_plain_text(doc.id, p).unwrap_or_default();
                assert!(text.trim().is_empty(), "page {p} still has text: {text}");
            }
        }
        assert_eq!(redaction_patterns().len(), 6);
        let sets = redaction_code_sets();
        assert!(!sets.is_empty());
        let first = sets[0].codes[0].clone();
        assert!(!redaction_code_overlay(sets[0].id.clone(), vec![first]).is_empty());
    }

    #[test]
    fn redact_as_image_burns_the_marks_into_a_picture_where_they_were() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let search = RedactSearch {
            mode: RedactSearchMode::Phrase,
            text: "Showcase".into(),
            words: String::new(),
            case_sensitive: false,
            whole_words: true,
            pattern: "phone".into(),
        };
        let found = engine.redact_search(doc.id, search, look()).unwrap().found;
        assert!(found > 0);
        let marked = engine.redaction_mark_pages(doc.id).unwrap();
        // Only some pages are refused (the tiling patterns and soft masks of the graphics
        // chapters…); the rest redact as text.
        let refused = engine.redaction_refused_pages(doc.id).unwrap();
        assert!(!refused.is_empty() && refused.len() < marked.len(), "{refused:?} of {marked:?}");
        let other = *marked.iter().find(|p| !refused.contains(p)).unwrap();
        let page = refused[0];
        // A mark's middle, in view space, before the page becomes a picture.
        let area = engine.redaction_hover_areas(doc.id, page).unwrap().into_iter().find(|a| a.redaction).unwrap();
        let (cx, cy) = (area.rects[0] + area.rects[2] / 2.0, area.rects[1] + area.rects[3] / 2.0);
        engine.redact_as_image(doc.id).unwrap();
        assert_eq!(engine.redaction_mark_count(doc.id).unwrap(), 0);
        assert!(engine.page_plain_text(doc.id, page).unwrap_or_default().trim().is_empty());
        let kept = engine.page_plain_text(doc.id, other).unwrap_or_default();
        assert!(!kept.trim().is_empty() && !kept.contains("Showcase"), "page {other}: {kept}");
        let bytes = engine.document_bytes(doc.id).unwrap();
        let mut r = pdfcraft_render::PageRenderer::new(std::sync::Arc::new(bytes), Default::default());
        let out = r.render(pdfcraft_render::RenderRequest { page: page as usize, scale: 1.0, ..Default::default() });
        assert!(out.error.is_none());
        let at = (cy.round() as usize * out.width as usize + cx.round() as usize) * 4;
        let px = &out.rgba[at..at + 4];
        assert!(px[0] < 40 && px[1] < 40 && px[2] < 40 && px[3] > 200, "the mark's middle is {px:?}, not its black box");
    }

    #[test]
    fn hidden_information_and_sanitize() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let hidden = engine.hidden_info(doc.id).unwrap();
        assert_eq!(hidden.len(), hidden_categories().len());
        let found: Vec<String> = hidden.iter().filter(|h| h.count > 0).map(|h| h.id.clone()).collect();
        assert!(!found.is_empty(), "the showcase has comments and fields");
        engine.remove_hidden(doc.id, found).unwrap();
        let s = engine.sanitize(doc.id);
        // Sanitizing what's left either works or says there is nothing to remove.
        assert!(s.is_ok() || matches!(s, Err(crate::BridgeError::Edit { .. })));
    }

    #[test]
    fn optimizer_presets_round_trip() {
        let d = optimize_defaults();
        assert_eq!(optimize_preset_of(d.clone()).as_deref(), Some("standard"));
        let m = optimize_preset("mobile".into());
        assert_eq!(optimize_preset_of(m.clone()).as_deref(), Some("mobile"));
        assert_eq!(m.color.target_ppi, 96.0);
        let mut custom = d;
        custom.color.target_ppi = 200.0;
        assert_eq!(optimize_preset_of(custom), None);
        assert_eq!(optimize_compatibilities()[0], "retain");
        assert_eq!(optimize_qualities().len(), 5);
    }

    #[test]
    fn optimizing_saves_a_copy() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let mut o = optimize_defaults();
        o.discard = vec!["metadata".into()];
        let job = engine.start_optimize(doc.id, o, false).unwrap();
        let status = wait(&engine, job);
        assert!(!status.failed, "{status:?}");
        let outcome = engine.optimize_outcome(job).unwrap();
        assert_eq!(outcome.suggested_name, "showcase (optimized).pdf");
        assert!(outcome.save, "{outcome:?}");
        let path = temp_dir("optimize").join(&outcome.suggested_name);
        let msg = engine.save_optimized(job, path.to_string_lossy().into_owned()).unwrap();
        assert!(msg.starts_with("Saved "), "{msg}");
        assert!(std::fs::metadata(&path).unwrap().len() > 0);
        assert!(!engine.space_audit(doc.id).unwrap().is_empty());
    }

    #[test]
    fn reducing_to_a_size_and_estimating_it() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let d = optimize_defaults();
        assert!(d.dedupe_streams && d.mrc_scans && !d.max_effort && !d.round_numbers);
        assert_eq!(d.mono.compression, MonoCompressionKind::Jbig2Lossless);
        let max = optimize_preset("maximum".into());
        assert!(max.max_effort && max.round_numbers);
        assert_eq!(optimize_preset_of(max).as_deref(), Some("maximum"));

        let estimate = engine.estimate_optimized_size(doc.id, d.clone(), true).unwrap();
        assert!(estimate.exact && estimate.estimated_bytes < estimate.original_bytes, "{estimate:?}");

        // Within reach: under the original.
        let target = estimate.original_bytes * 3 / 4;
        let job = engine.start_target_size(doc.id, d.clone(), target).unwrap();
        let status = wait(&engine, job);
        assert!(!status.failed, "{status:?}");
        let outcome = engine.target_size_outcome(job).unwrap();
        assert!(outcome.save && outcome.reached && outcome.achieved_bytes <= target, "{outcome:?}");
        assert_eq!(outcome.suggested_name, "showcase (reduced).pdf");
        let path = temp_dir("target").join(&outcome.suggested_name);
        let msg = engine.save_optimized(job, path.to_string_lossy().into_owned()).unwrap();
        assert!(msg.starts_with("Saved "), "{msg}");
        assert_eq!(std::fs::metadata(&path).unwrap().len(), outcome.achieved_bytes);

        // Out of reach: the smallest copy, and why.
        let job = engine.start_target_size(doc.id, d, 10_000).unwrap();
        assert!(!wait(&engine, job).failed);
        let outcome = engine.target_size_outcome(job).unwrap();
        assert!(outcome.save && !outcome.reached && outcome.attempts == 2, "{outcome:?}");
        assert!(outcome.message.as_deref().is_some_and(|m| m.starts_with("Couldn't get it under")), "{outcome:?}");
    }

    #[test]
    fn exports_text_images_and_office() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let dir = temp_dir("export");
        let text = ExportOptions { kind: ExportKind::Text, pages: vec![0, 1], dpi: 150.0, format: ExportImageFormat::Png, quality: 85, min_side: 0 };
        let s = wait(&engine, engine.start_export(doc.id, text, dir.to_string_lossy().into_owned()).unwrap());
        assert!(!s.failed, "{s:?}");
        assert!(s.message.as_deref().unwrap_or("").starts_with("Exported the text of 2 pages"), "{s:?}");
        assert!(dir.join("showcase.txt").exists());
        let image = ExportOptions { kind: ExportKind::Image, pages: vec![0], dpi: 72.0, format: ExportImageFormat::Jpeg, quality: 80, min_side: 0 };
        let s = wait(&engine, engine.start_export(doc.id, image, dir.to_string_lossy().into_owned()).unwrap());
        assert!(!s.failed, "{s:?}");
        assert!(dir.join("showcase_page_1.jpg").exists() || dir.join("showcase_page_1.jpeg").exists());
        let docx = dir.join("showcase.docx");
        engine.export_office(doc.id, OfficeKind::Docx, docx.to_string_lossy().into_owned()).unwrap();
        assert!(std::fs::metadata(&docx).unwrap().len() > 100);
        assert_eq!(office_extension(OfficeKind::Rtf), "rtf");
        let none = ExportOptions { kind: ExportKind::Text, pages: vec![], dpi: 150.0, format: ExportImageFormat::Png, quality: 85, min_side: 0 };
        assert!(engine.start_export(doc.id, none, dir.to_string_lossy().into_owned()).is_err());
    }

    #[test]
    fn pdfa_declares_and_verifies() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        let d = engine.pdfa_declared(doc.id).unwrap();
        assert!(!d.shown.is_empty());
        assert!(!d.remove_label.is_empty());
        let issues = engine.pdfa_verify(doc.id, 2).unwrap();
        assert!(issues.iter().all(|i| !i.clause.is_empty()));
        assert_eq!(pdfa_level_label(3), "PDF/A-3b");
    }

    #[test]
    fn camera_corners_scan_clean_and_actions() {
        let engine = Engine::new();
        let doc = engine.open_file(fixture(), None).unwrap();
        assert_eq!(engine.camera_corners(doc.id, 0).unwrap().len(), 8);
        let job = engine.start_scan_clean(doc.id, vec![0], 50, true, false).unwrap();
        wait(&engine, job);
        let outcome = engine.finish_scan_clean(job).unwrap();
        assert!(!outcome.message.is_empty());
        assert!(engine.start_scan_clean(doc.id, vec![], 0, false, false).is_err(), "no filter, nothing to do");
        assert!(scan_builtin_actions().iter().any(|a| a.name == "Optimize Scanned Documents"));
        assert!(start_action("No such action".into(), vec![], "/tmp".into()).is_err());
        assert!(!ocr_languages().is_empty());
        assert_eq!(ocr_defaults().dpi, 300);
    }

    #[test]
    fn jobs_that_are_gone_are_errors() {
        let engine = Engine::new();
        assert!(engine.job_status(u64::MAX).is_err());
        assert!(engine.cancel_job(u64::MAX).is_err());
    }
}
