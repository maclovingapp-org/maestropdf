//! Document properties, print, word count, preferences the engine keeps, notices (file changed
//! on disk, repairs, render warnings) and crash recovery.
//!
//! Mirrors the upstream app's `dialogs.rs` (Document Properties), `print_ui` (Print), `word_count_ui`,
//! `dialogs/preferences.rs` (the engine-side settings) and `persist/recovery.rs`.

use std::sync::{Arc, Mutex};

use pdfcraft_engine::print::{self, BookletSubset, Content, Layout, Orientation, PageOrder, SizeMode, Subset};
use pdfcraft_engine::{Edit, InitialLayout, InitialView, Magnification, Navigation};
use pdfcraft_render::ReadingColors;

use crate::{BridgeError, DocumentSummary, Engine, doc};

// MARK: - Document Properties

/// `/PageMode` on opening (Initial View ▸ Navigation tab).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum NavigationTab {
    PageOnly,
    Bookmarks,
    Pages,
    Attachments,
    Layers,
}

/// `/PageLayout` (Initial View ▸ Page layout).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OpeningLayout {
    Default,
    SinglePage,
    SinglePageContinuous,
    TwoUp,
    TwoUpContinuous,
    TwoUpCoverPage,
    TwoUpContinuousCoverPage,
}

/// Initial View ▸ Magnification.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum OpeningMagnification {
    Default,
    ActualSize,
    FitPage,
    FitWidth,
    FitHeight,
    FitVisible,
    Percent { percent: f64 },
}

/// Document Properties ▸ Initial View plus the reading options on Advanced (binding, language).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InitialViewInfo {
    pub navigation: NavigationTab,
    pub layout: OpeningLayout,
    pub magnification: OpeningMagnification,
    /// 0-based page the document opens to.
    pub page: u32,
    pub fit_window: bool,
    pub center_window: bool,
    pub full_screen: bool,
    /// Show: Document Title (else File Name).
    pub display_title: bool,
    pub hide_menubar: bool,
    pub hide_toolbar: bool,
    pub hide_window_ui: bool,
    pub language: Option<String>,
    /// Binding: Right Edge.
    pub right_to_left: bool,
}

/// How the document was opened, for Security ▸ Opened with.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OpenedWith {
    /// Protection set in this session, applied when the document is saved.
    Pending,
    Owner,
    User,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintingAllowed {
    NotAllowed,
    HighResolution,
    LowResolution,
}

/// Document Properties ▸ Security for a protected document.
#[derive(Clone, Debug, uniffi::Record)]
pub struct SecurityInfo {
    /// "AES, 256-bit" and so on.
    pub encryption: String,
    pub opened_with: OpenedWith,
    pub printing: PrintingAllowed,
    pub changing: bool,
    pub assembly: bool,
    pub copying: bool,
    pub copying_for_accessibility: bool,
    pub commenting: bool,
    pub filling_forms: bool,
}

/// One row of Document Properties ▸ Fonts.
#[derive(Clone, Debug, uniffi::Record)]
pub struct FontRow {
    pub name: String,
    pub kind: String,
    pub encoding: Option<String>,
    pub embedded: bool,
    pub subset: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct CustomProperty {
    pub name: String,
    pub value: String,
}

/// Everything Document Properties shows, read when the dialog opens.
#[derive(Clone, Debug, uniffi::Record)]
pub struct DocumentProperties {
    /// The file name (Description ▸ File).
    pub file: String,
    pub location: Option<String>,
    pub title: String,
    pub author: String,
    pub subject: String,
    pub keywords: String,
    pub application: Option<String>,
    pub producer: Option<String>,
    /// Description, Initial View and Custom can be edited.
    pub allows_modification: bool,
    pub allows_security_change: bool,
    pub can_unlock: bool,
    /// `None`: no security.
    pub security: Option<SecurityInfo>,
    pub fonts: Vec<FontRow>,
    pub custom: Vec<CustomProperty>,
    pub initial_view: InitialViewInfo,
    pub pdf_version: String,
    pub file_size: u64,
    /// The first page's displayed size in points.
    pub page_width: f64,
    pub page_height: f64,
    pub page_count: u32,
    pub tagged: bool,
    pub form_fields: u32,
    pub comments: u32,
    pub layers: u32,
    pub attachments: u32,
    pub javascript: bool,
    /// Saved revisions of the file (incremental updates); more than one offers "View revision".
    pub revisions: u32,
    pub repair_log: Vec<String>,
}

/// What the Description, Initial View and Custom tabs hold when OK is pressed.
#[derive(Clone, Debug, uniffi::Record)]
pub struct PropertiesDraft {
    pub title: String,
    pub author: String,
    pub subject: String,
    pub keywords: String,
    pub initial_view: InitialViewInfo,
    pub custom: Vec<CustomProperty>,
}

/// One row of Document Properties ▸ Space Audit.
#[derive(Clone, Debug, uniffi::Record)]
pub struct SpaceUseRow {
    pub label: String,
    pub bytes: u64,
    pub percent: f64,
}

const INFO_KEYS: [&str; 4] = ["Title", "Author", "Subject", "Keywords"];

fn count(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn view_info(v: &InitialView) -> InitialViewInfo {
    InitialViewInfo {
        navigation: match v.navigation {
            Navigation::PageOnly => NavigationTab::PageOnly,
            Navigation::Bookmarks => NavigationTab::Bookmarks,
            Navigation::Pages => NavigationTab::Pages,
            Navigation::Attachments => NavigationTab::Attachments,
            Navigation::Layers => NavigationTab::Layers,
        },
        layout: match v.layout {
            InitialLayout::Default => OpeningLayout::Default,
            InitialLayout::SinglePage => OpeningLayout::SinglePage,
            InitialLayout::SinglePageContinuous => OpeningLayout::SinglePageContinuous,
            InitialLayout::TwoUp => OpeningLayout::TwoUp,
            InitialLayout::TwoUpContinuous => OpeningLayout::TwoUpContinuous,
            InitialLayout::TwoUpCoverPage => OpeningLayout::TwoUpCoverPage,
            InitialLayout::TwoUpContinuousCoverPage => OpeningLayout::TwoUpContinuousCoverPage,
        },
        magnification: match v.magnification {
            Magnification::Default => OpeningMagnification::Default,
            Magnification::ActualSize => OpeningMagnification::ActualSize,
            Magnification::FitPage => OpeningMagnification::FitPage,
            Magnification::FitWidth => OpeningMagnification::FitWidth,
            Magnification::FitHeight => OpeningMagnification::FitHeight,
            Magnification::FitVisible => OpeningMagnification::FitVisible,
            Magnification::Percent(percent) => OpeningMagnification::Percent { percent },
        },
        page: count(v.page),
        fit_window: v.fit_window,
        center_window: v.center_window,
        full_screen: v.full_screen,
        display_title: v.display_title,
        hide_menubar: v.hide_menubar,
        hide_toolbar: v.hide_toolbar,
        hide_window_ui: v.hide_window_ui,
        language: v.language.clone(),
        right_to_left: v.right_to_left,
    }
}

/// The engine's initial view with the draft's choices (fields the dialog doesn't show, such as
/// the navigation after full screen, stay as the document has them).
fn view_from(base: &InitialView, v: &InitialViewInfo) -> InitialView {
    InitialView {
        navigation: match v.navigation {
            NavigationTab::PageOnly => Navigation::PageOnly,
            NavigationTab::Bookmarks => Navigation::Bookmarks,
            NavigationTab::Pages => Navigation::Pages,
            NavigationTab::Attachments => Navigation::Attachments,
            NavigationTab::Layers => Navigation::Layers,
        },
        layout: match v.layout {
            OpeningLayout::Default => InitialLayout::Default,
            OpeningLayout::SinglePage => InitialLayout::SinglePage,
            OpeningLayout::SinglePageContinuous => InitialLayout::SinglePageContinuous,
            OpeningLayout::TwoUp => InitialLayout::TwoUp,
            OpeningLayout::TwoUpContinuous => InitialLayout::TwoUpContinuous,
            OpeningLayout::TwoUpCoverPage => InitialLayout::TwoUpCoverPage,
            OpeningLayout::TwoUpContinuousCoverPage => InitialLayout::TwoUpContinuousCoverPage,
        },
        magnification: match v.magnification {
            OpeningMagnification::Default => Magnification::Default,
            OpeningMagnification::ActualSize => Magnification::ActualSize,
            OpeningMagnification::FitPage => Magnification::FitPage,
            OpeningMagnification::FitWidth => Magnification::FitWidth,
            OpeningMagnification::FitHeight => Magnification::FitHeight,
            OpeningMagnification::FitVisible => Magnification::FitVisible,
            OpeningMagnification::Percent { percent } => Magnification::Percent(percent),
        },
        page: usize::try_from(v.page).unwrap_or(0),
        fit_window: v.fit_window,
        center_window: v.center_window,
        full_screen: v.full_screen,
        display_title: v.display_title,
        hide_menubar: v.hide_menubar,
        hide_toolbar: v.hide_toolbar,
        hide_window_ui: v.hide_window_ui,
        language: v.language.as_ref().map(|l| l.trim().to_owned()).filter(|l| !l.is_empty()),
        right_to_left: v.right_to_left,
        ..base.clone()
    }
}

/// The edits that make the document match the draft (upstream `draft_changes`): changed info
/// entries, the initial view, then deleted custom properties cleared and new or changed ones set.
fn draft_edits(d: &pdfcraft_engine::Document, draft: &PropertiesDraft) -> Vec<Edit> {
    let values = [&draft.title, &draft.author, &draft.subject, &draft.keywords];
    let mut edits: Vec<Edit> = INFO_KEYS
        .iter()
        .zip(values)
        .filter(|(k, v)| d.info_value(k).unwrap_or_default().trim() != v.trim())
        .map(|(k, v)| Edit::SetInfo { key: (*k).to_owned(), value: v.clone() })
        .collect();
    let current = d.initial_view();
    let wanted = view_from(&current, &draft.initial_view);
    if wanted != current {
        edits.push(Edit::SetInitialView(Box::new(wanted)));
    }
    let before = d.custom_info();
    for (k, _) in before.iter().filter(|(k, _)| !draft.custom.iter().any(|p| &p.name == k)) {
        edits.push(Edit::SetInfo { key: k.clone(), value: String::new() });
    }
    for p in draft.custom.iter().filter(|p| !before.iter().any(|(n, w)| *n == p.name && *w == p.value)) {
        edits.push(Edit::SetInfo { key: p.name.clone(), value: p.value.clone() });
    }
    edits
}

#[uniffi::export]
impl Engine {
    /// Document Properties, as the document is now (the Fonts list refreshed after content edits).
    pub fn document_properties(&self, document: u64) -> Result<DocumentProperties, BridgeError> {
        let mut session = self.lock()?;
        session.refresh_fonts(doc(document));
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let i = &d.info;
        let security = d.security_summary().map(|s| {
            let p = s.permissions;
            SecurityInfo {
                encryption: s.method.clone(),
                opened_with: if s.pending {
                    OpenedWith::Pending
                } else if s.owner {
                    OpenedWith::Owner
                } else {
                    OpenedWith::User
                },
                printing: if !p.print() {
                    PrintingAllowed::NotAllowed
                } else if p.print_high_quality() {
                    PrintingAllowed::HighResolution
                } else {
                    PrintingAllowed::LowResolution
                },
                changing: p.modify(),
                assembly: p.assemble(),
                copying: p.copy(),
                copying_for_accessibility: p.extract_for_accessibility(),
                commenting: p.annotate(),
                filling_forms: p.fill_forms(),
            }
        });
        let first = i.pages.first();
        Ok(DocumentProperties {
            file: d.name.clone(),
            location: d.path.clone(),
            title: d.info_value("Title").unwrap_or_default(),
            author: d.info_value("Author").unwrap_or_default(),
            subject: d.info_value("Subject").unwrap_or_default(),
            keywords: d.info_value("Keywords").unwrap_or_default(),
            application: i.creator.clone(),
            producer: i.producer.clone(),
            allows_modification: d.allows_modification(),
            allows_security_change: d.allows_security_change(),
            can_unlock: d.can_unlock(),
            security,
            fonts: i
                .fonts
                .iter()
                .map(|f| FontRow { name: f.name.clone(), kind: f.kind.clone(), encoding: f.encoding.clone(), embedded: f.embedded, subset: f.subset })
                .collect(),
            custom: d.custom_info().into_iter().map(|(name, value)| CustomProperty { name, value }).collect(),
            initial_view: view_info(&d.initial_view()),
            pdf_version: i.pdf_version.clone(),
            file_size: u64::try_from(i.file_size).unwrap_or(u64::MAX),
            page_width: first.map_or(0.0, |p| f64::from(p.width)),
            page_height: first.map_or(0.0, |p| f64::from(p.height)),
            page_count: count(i.pages.len()),
            tagged: i.tagged,
            form_fields: count(i.fields.len()),
            comments: count(i.annotations.len()),
            layers: count(i.layers.len()),
            attachments: count(i.attachments.len()),
            javascript: i.has_javascript,
            revisions: count(d.revision_ends().len()),
            repair_log: d.repair_log(),
        })
    }

    /// Document Properties ▸ Space Audit: what takes up the space in the file, by kind.
    pub fn dialogs_space_audit(&self, document: u64) -> Result<Vec<SpaceUseRow>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.audit_space()
            .into_iter()
            .filter(|r| r.bytes > 0)
            .map(|r| {
                // The audit's PDF graphics objects, not the redaction search patterns.
                let label = if r.category == pdfcraft_engine::optimize::SpaceCategory::Patterns {
                    "Patterns (graphics objects)".to_owned()
                } else {
                    r.category.label().to_owned()
                };
                SpaceUseRow { label, bytes: r.bytes, percent: r.percent }
            })
            .collect())
    }

    /// Why `name` can't be a custom property name, or `None` when it can (Custom tab).
    pub fn custom_key_problem(&self, name: String) -> Option<String> {
        pdfcraft_engine::check_custom_key(&name).err().map(|e| e.to_string())
    }

    /// The document information has an entry `key` of any type, listed in Custom or not.
    pub fn has_info_entry(&self, document: u64, key: String) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.has_info(&key))
    }

    /// How many changes OK would make; zero shows Close instead of OK / Cancel.
    pub fn properties_change_count(&self, document: u64, draft: PropertiesDraft) -> Result<u32, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(count(draft_edits(d, &draft).len()))
    }

    /// OK in Document Properties: one undo step "Change document properties".
    pub fn apply_document_properties(&self, document: u64, draft: PropertiesDraft) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let edits = draft_edits(d, &draft);
            if !edits.is_empty() {
                session.apply(doc(document), Edit::Batch { label: "Change document properties".into(), edits })?;
            }
        }
        self.summary_of(document)
    }

    /// Advanced ▸ View revision `n` (1 = the oldest): the file as it was saved then, as a new,
    /// unsaved document.
    pub fn open_saved_revision(&self, document: u64, n: u32) -> Result<DocumentSummary, BridgeError> {
        let id = {
            let mut session = self.lock()?;
            session.open_revision(doc(document), usize::try_from(n).unwrap_or(0)).map_err(|message| BridgeError::Open { message })?
        };
        self.summary_of(id.0)
    }
}

// MARK: - Print

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintWhich {
    All,
    Current,
    Range,
    Selected,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintSubset {
    All,
    Odd,
    Even,
}

/// Page Sizing & Handling tabs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintHandling {
    Size,
    Poster,
    Multiple,
    Booklet,
    Label,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintSizeMode {
    Fit,
    Actual,
    Shrink,
    Custom,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintPageOrder {
    Horizontal,
    HorizontalReversed,
    Vertical,
    VerticalReversed,
    CutStack,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintBookletSubset {
    BothSides,
    FrontOnly,
    BackOnly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintOrientation {
    Auto,
    Portrait,
    Landscape,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintContent {
    Document,
    DocumentAndMarkups,
    DocumentAndStamps,
    FormFieldsOnly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PrintDuplex {
    PrinterDefault,
    Off,
    LongEdge,
    ShortEdge,
}

/// The Print dialog's choices (upstream `PrintDraft`, without the printer, which the native
/// print panel chooses).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PrintOptions {
    pub grayscale: bool,
    pub duplex: PrintDuplex,
    pub which: PrintWhich,
    pub range: String,
    /// 0-based pages for `Selected`.
    pub selected: Vec<u32>,
    pub current_page: u32,
    pub subset: PrintSubset,
    pub reverse: bool,
    pub handling: PrintHandling,
    pub size: PrintSizeMode,
    pub custom_scale: f64,
    pub per_sheet: u32,
    pub order: PrintPageOrder,
    pub border: bool,
    pub auto_rotate: bool,
    pub booklet_subset: PrintBookletSubset,
    pub right_binding: bool,
    pub poster_scale: f64,
    pub overlap: f64,
    pub cut_marks: bool,
    pub label_flip: bool,
    pub orientation: PrintOrientation,
    pub content: PrintContent,
    pub as_image: bool,
    pub dpi: f64,
    /// Index into `print_papers()`.
    pub paper: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PaperInfo {
    pub name: String,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PrintSheetInfo {
    pub width: f64,
    pub height: f64,
    /// The first placed page's scale in percent (Size handling shows "PDF scale").
    pub first_scale: Option<f64>,
}

/// The sheets the options lay out, or why they can't be printed.
#[derive(Clone, Debug, uniffi::Record)]
pub struct PrintPlan {
    pub sheets: Vec<PrintSheetInfo>,
    pub error: Option<String>,
}

/// The paper index the 4 × 6 in shipping label uses (Label handling switches to it).
#[uniffi::export]
pub fn print_label_paper() -> u32 {
    count(print::LABEL_PAPER)
}

/// The papers the Print dialog offers, in the upstream app's order.
#[uniffi::export]
pub fn print_papers() -> Vec<PaperInfo> {
    print::PAPERS.iter().map(|(name, (w, h))| PaperInfo { name: (*name).to_owned(), width: *w, height: *h }).collect()
}

/// The standard paper matching a page size in points, either way round ("Match page at 100%").
#[uniffi::export]
pub fn print_matching_paper(width: f64, height: f64) -> Option<u32> {
    print::matching_paper((width, height)).map(count)
}

fn print_settings(o: &PrintOptions, count_pages: usize, labels: &[String]) -> Result<print::Settings, String> {
    let cut_stack = o.handling == PrintHandling::Multiple && o.order == PrintPageOrder::CutStack;
    if cut_stack && matches!(o.duplex, PrintDuplex::LongEdge | PrintDuplex::ShortEdge) {
        return Err("Cut and stack needs Two-sided: Off. Print single-sided sheets.".into());
    }
    let subset = match o.subset {
        PrintSubset::All => Subset::All,
        PrintSubset::Odd => Subset::Odd,
        PrintSubset::Even => Subset::Even,
    };
    let listed = |pages: &[usize]| print::select_listed(count_pages, pages, subset, o.reverse);
    let pages = match o.which {
        PrintWhich::Selected => {
            let picked: Vec<usize> = o.selected.iter().filter_map(|p| usize::try_from(*p).ok()).collect();
            listed(&picked)
        }
        PrintWhich::Current => listed(&[usize::try_from(o.current_page).unwrap_or(0)]),
        PrintWhich::All => print::select_pages(count_pages, None, labels, subset, o.reverse),
        PrintWhich::Range => print::select_pages(count_pages, Some(&o.range), labels, subset, o.reverse),
    }
    .map_err(|e| {
        let text = e.said(&print::in_english);
        let mut chars = text.chars();
        chars.next().map(|c| c.to_uppercase().collect::<String>() + chars.as_str()).unwrap_or_default()
    })?;
    let layout = match o.handling {
        PrintHandling::Size => Layout::Size(match o.size {
            PrintSizeMode::Fit => SizeMode::Fit,
            PrintSizeMode::Actual => SizeMode::Actual,
            PrintSizeMode::Shrink => SizeMode::Shrink,
            PrintSizeMode::Custom => SizeMode::Custom(o.custom_scale.clamp(1.0, 1000.0)),
        }),
        PrintHandling::Multiple => match Layout::multiple(usize::try_from(o.per_sheet).unwrap_or(2)) {
            Layout::Multiple { cols, rows, per_sheet, .. } => Layout::Multiple {
                cols,
                rows,
                per_sheet,
                order: match o.order {
                    PrintPageOrder::Horizontal => PageOrder::Horizontal,
                    PrintPageOrder::HorizontalReversed => PageOrder::HorizontalReversed,
                    PrintPageOrder::Vertical => PageOrder::Vertical,
                    PrintPageOrder::VerticalReversed => PageOrder::VerticalReversed,
                    PrintPageOrder::CutStack => PageOrder::CutStack,
                },
                border: o.border,
                auto_rotate: o.auto_rotate,
            },
            other => other,
        },
        PrintHandling::Booklet => Layout::Booklet {
            subset: match o.booklet_subset {
                PrintBookletSubset::BothSides => BookletSubset::BothSides,
                PrintBookletSubset::FrontOnly => BookletSubset::FrontOnly,
                PrintBookletSubset::BackOnly => BookletSubset::BackOnly,
            },
            binding: if o.right_binding { print::Binding::Right } else { print::Binding::Left },
        },
        PrintHandling::Poster => {
            Layout::Poster { scale: o.poster_scale.clamp(10.0, 1000.0), overlap: o.overlap.clamp(0.0, 144.0), cut_marks: o.cut_marks }
        }
        PrintHandling::Label => Layout::Label { flip: o.label_flip },
    };
    let paper = print::PAPERS.get(usize::try_from(o.paper).unwrap_or(0)).or(print::PAPERS.first()).map_or((612.0, 792.0), |p| p.1);
    Ok(print::Settings {
        pages,
        paper,
        orientation: match o.orientation {
            PrintOrientation::Auto => Orientation::Auto,
            PrintOrientation::Portrait => Orientation::Portrait,
            PrintOrientation::Landscape => Orientation::Landscape,
        },
        layout,
        content: match o.content {
            PrintContent::Document => Content::Document,
            PrintContent::DocumentAndMarkups => Content::DocumentAndMarkups,
            PrintContent::DocumentAndStamps => Content::DocumentAndStamps,
            PrintContent::FormFieldsOnly => Content::FormFieldsOnly,
        },
        raster: o.as_image.then_some(print::Raster { dpi: o.dpi.clamp(72.0, 600.0), grayscale: o.grayscale }),
        crops: Vec::new(),
    })
}

/// Label printing reads at most this many pages' printed areas (upstream `LABEL_CROP_PAGES`);
/// the rest print whole.
const LABEL_CROP_PAGES: usize = 50;

/// The normalised bounds `[u0, v0, u1, v1]` of the pixels that aren't (near) white, if any
/// (upstream `zoom_snap::ink_bounds`).
fn ink_bounds(w: usize, h: usize, rgba: &[u8]) -> Option<[f32; 4]> {
    if w == 0 || h == 0 || rgba.len() < w.checked_mul(h)?.checked_mul(4)? {
        return None;
    }
    let ink = |p: &[u8]| p.len() == 4 && p[3] > 16 && (p[0] < 240 || p[1] < 240 || p[2] < 240);
    let (mut x0, mut y0, mut x1, mut y1) = (w, h, 0, 0);
    for (y, row) in rgba.chunks_exact(w * 4).take(h).enumerate() {
        for (x, p) in row.chunks_exact(4).enumerate() {
            if ink(p) {
                x0 = x0.min(x);
                x1 = x1.max(x + 1);
                y0 = y0.min(y);
                y1 = y1.max(y + 1);
            }
        }
    }
    #[allow(clippy::cast_precision_loss)]
    let n = |v: usize, of: usize| v as f32 / of as f32;
    (x1 > x0 && y1 > y0).then(|| [n(x0, w), n(y0, h), n(x1, w), n(y1, h)])
}

/// What one label-crop pass read: the document and edit generation, the pages, the crops.
type CropCache = Option<(u64, u64, Vec<usize>, Vec<Option<print::Crop>>)>;

/// The last label crops, so the preview and Print don't render the pages again for every change.
static LABEL_CROPS: Mutex<CropCache> = Mutex::new(None);

impl Engine {
    /// Label printing: each printed page's printed area (a quick low-resolution render, as Fit
    /// Visible does) and which way its text runs (upstream `read_label_crops`). Only the pages
    /// being printed are read, at most [`LABEL_CROP_PAGES`] of them; the result is reused until the
    /// pages or the document change. The session is unlocked while pages render.
    fn label_crops(&self, document: u64, pages: &[usize]) -> Result<Vec<Option<print::Crop>>, BridgeError> {
        let mut pages = pages.to_vec();
        pages.sort_unstable();
        pages.dedup();
        pages.truncate(LABEL_CROP_PAGES);
        let (generation, bytes, password, sizes, up) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let generation = d.edit_generation();
            if let Ok(cache) = LABEL_CROPS.lock()
                && let Some((id, g, p, crops)) = cache.as_ref()
                && *id == document
                && *g == generation
                && *p == pages
            {
                return Ok(crops.clone());
            }
            let sizes: Vec<(f64, f64)> = d.info.pages.iter().map(|p| (f64::from(p.width), f64::from(p.height))).collect();
            (generation, d.bytes.clone(), d.password.clone(), sizes, session.print_text_up(doc(document), &pages))
        };
        let config = pdfcraft_render::RenderConfig { password: password.as_deref().map(Arc::from), ..Default::default() };
        let mut renderer = pdfcraft_render::PageRenderer::new(bytes, config);
        let crops: Vec<Option<print::Crop>> = sizes
            .iter()
            .enumerate()
            .map(|(page, &(w, h))| {
                if pages.binary_search(&page).is_err() || w <= 0.0 || h <= 0.0 {
                    return None;
                }
                #[allow(clippy::cast_possible_truncation)]
                let scale = (1000.0 / w.max(h) as f32).clamp(0.1, 4.0);
                let out = renderer.render(pdfcraft_render::RenderRequest {
                    page,
                    kind: pdfcraft_render::RequestKind::Pixels,
                    tile: None,
                    scale,
                    tag: 0,
                    preview: false,
                });
                let [u0, v0, u1, v1] = ink_bounds(usize::try_from(out.width).ok()?, usize::try_from(out.height).ok()?, &out.rgba)?;
                // Image rows run down from the top; PDF space runs up. Half a millimetre of slack.
                let pad = 1.5;
                let rect = [f64::from(u0) * w - pad, (1.0 - f64::from(v1)) * h - pad, f64::from(u1) * w + pad, (1.0 - f64::from(v0)) * h + pad];
                Some(print::Crop { rect, text_up: up.get(page).copied().unwrap_or(false) })
            })
            .collect();
        if let Ok(mut cache) = LABEL_CROPS.lock() {
            *cache = Some((document, generation, pages, crops.clone()));
        }
        Ok(crops)
    }

    /// The print settings for `options`, with label crops read when Label handling is on.
    fn print_settings_for(&self, document: u64, options: &PrintOptions) -> Result<Result<print::Settings, String>, BridgeError> {
        let (count_pages, labels) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            (d.info.pages.len(), d.info.pages.iter().map(|p| p.label.clone()).collect::<Vec<String>>())
        };
        let mut settings = match print_settings(options, count_pages, &labels) {
            Ok(s) => s,
            Err(e) => return Ok(Err(e)),
        };
        if options.handling == PrintHandling::Label {
            settings.crops = self.label_crops(document, &settings.pages)?;
        }
        Ok(Ok(settings))
    }
}

#[uniffi::export]
impl Engine {
    /// The sheets Print would produce (for the preview's "Sheet s of n" and "PDF scale").
    pub fn print_plan(&self, document: u64, options: PrintOptions) -> Result<PrintPlan, BridgeError> {
        let settings = match self.print_settings_for(document, &options)? {
            Ok(s) => s,
            Err(error) => return Ok(PrintPlan { sheets: Vec::new(), error: Some(error) }),
        };
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let sizes: Vec<(f64, f64)> = d.info.pages.iter().map(|p| (f64::from(p.width), f64::from(p.height))).collect();
        match print::layout(&sizes, &settings) {
            Ok(sheets) => Ok(PrintPlan {
                sheets: sheets
                    .iter()
                    .map(|s| PrintSheetInfo {
                        width: s.size.0,
                        height: s.size.1,
                        first_scale: s.placed.first().map(|p| p.matrix.0[0].hypot(p.matrix.0[1]) * 100.0),
                    })
                    .collect(),
                error: None,
            }),
            Err(e) => Ok(PrintPlan { sheets: Vec::new(), error: Some(e.to_string()) }),
        }
    }

    /// The print-ready PDF for the options: sheets laid out on the paper, for the native print
    /// panel or Save as PDF.
    pub fn print_document(&self, document: u64, options: PrintOptions) -> Result<Vec<u8>, BridgeError> {
        let settings = self.print_settings_for(document, &options)?.map_err(|message| BridgeError::Edit { message })?;
        let session = self.lock()?;
        Ok(session.print_pdf(doc(document), &settings)?)
    }
}

// MARK: - Word count

#[derive(Clone, Debug, uniffi::Record)]
pub struct WordCountReport {
    pub words: u64,
    pub characters: u64,
    pub characters_without_spaces: u64,
    pub pages_counted: u32,
    pub pages_without_text: u32,
    pub unclassified_structure: bool,
}

#[uniffi::export]
impl Engine {
    /// Why the document's words can't be counted (copying is not permitted), or `None`.
    pub fn word_count_blocked(&self, document: u64) -> Result<Option<String>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.check_copying().err().map(|e| e.to_string()))
    }

    /// Word count of the whole document or one page (0-based). Reads one page at a time; call
    /// it off the main thread.
    pub fn word_count(
        &self,
        document: u64,
        page: Option<u32>,
        exclude_tables: bool,
        exclude_code: bool,
        exclude_images: bool,
    ) -> Result<WordCountReport, BridgeError> {
        self.word_count_inner(document, page, exclude_tables, exclude_code, exclude_images, |_| true)
    }

    /// [`Self::word_count`] that reports the pages read so far ("Counting words… {n} pages read")
    /// and stops when `progress` returns `false` (upstream cancels a count whose document, page or
    /// exclusions changed).
    pub fn word_count_with_progress(
        &self,
        document: u64,
        page: Option<u32>,
        exclude_tables: bool,
        exclude_code: bool,
        exclude_images: bool,
        progress: Arc<dyn WordCountProgress>,
    ) -> Result<WordCountReport, BridgeError> {
        self.word_count_inner(document, page, exclude_tables, exclude_code, exclude_images, |n| progress.pages_read(count(n)))
    }
}

/// Receives the word count's progress; return `false` from `pages_read` to stop counting.
#[uniffi::export(with_foreign)]
pub trait WordCountProgress: Send + Sync {
    fn pages_read(&self, pages: u32) -> bool;
}

impl Engine {
    fn word_count_inner(
        &self,
        document: u64,
        page: Option<u32>,
        exclude_tables: bool,
        exclude_code: bool,
        exclude_images: bool,
        progress: impl FnMut(usize) -> bool,
    ) -> Result<WordCountReport, BridgeError> {
        let source = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            d.check_copying()?;
            d.export_source()
        };
        let pages: Vec<usize> = match page {
            Some(p) => vec![usize::try_from(p).unwrap_or(0)],
            None => (0..source.pages).collect(),
        };
        let options = pdfcraft_engine::word_count::Options { exclude_tables, exclude_code, exclude_images };
        let report = pdfcraft_engine::word_count::count(source, &pages, options, progress).map_err(|message| BridgeError::Edit { message })?;
        let wide = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
        Ok(WordCountReport {
            words: wide(report.total.words),
            characters: wide(report.total.characters),
            characters_without_spaces: wide(report.total.characters_without_spaces),
            pages_counted: count(report.pages.len()),
            pages_without_text: count(report.pages_without_text),
            unclassified_structure: report.unclassified_structure,
        })
    }
}

// MARK: - Preferences kept by the engine

#[derive(Clone, Debug, uniffi::Record)]
pub struct DateLanguageInfo {
    pub code: String,
    pub name: String,
}

/// Reading colours (Preferences ▸ Appearance). `None` params = Off.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ReadingColorsInfo {
    /// sRGB as 0xRRGGBB.
    pub text: u32,
    pub background: u32,
    pub only_black: bool,
    pub line_art: bool,
}

fn rgb(v: u32) -> [u8; 3] {
    let [_, r, g, b] = v.to_be_bytes();
    [r, g, b]
}

/// Fill & Sign ▸ Date format presets.
#[uniffi::export]
pub fn date_format_presets() -> Vec<String> {
    pdfcraft_engine::dates::DATE_FORMATS.iter().map(|f| (*f).to_owned()).collect()
}

/// Fill & Sign ▸ Date ▸ Language choices.
#[uniffi::export]
pub fn date_languages() -> Vec<DateLanguageInfo> {
    pdfcraft_engine::dates::DATE_LANGUAGES.iter().map(|l| DateLanguageInfo { code: l.code.to_owned(), name: l.name.to_owned() }).collect()
}

/// Characters of `text` Fill & Sign can't write into a PDF yet (each once).
#[uniffi::export]
pub fn date_unwritable(text: String) -> String {
    pdfcraft_engine::dates::unwritable(&text)
}

#[uniffi::export]
impl Engine {
    pub fn javascript_enabled(&self) -> Result<bool, BridgeError> {
        Ok(self.lock()?.javascript())
    }

    /// Preferences ▸ JavaScript ▸ Enable Acrobat JavaScript.
    pub fn set_javascript_enabled(&self, on: bool) -> Result<(), BridgeError> {
        self.lock()?.set_javascript(on);
        Ok(())
    }

    pub fn date_format(&self) -> Result<String, BridgeError> {
        Ok(self.lock()?.date_format().to_owned())
    }

    /// Set the Fill & Sign date pattern; an unusable one is refused (the previous one stays).
    pub fn set_date_format(&self, format: String) -> Result<(), BridgeError> {
        self.lock()?.set_date_format(&format).map_err(|message| BridgeError::Edit { message })
    }

    pub fn date_language(&self) -> Result<Option<String>, BridgeError> {
        Ok(self.lock()?.date_language().map(str::to_owned))
    }

    /// `None` follows the interface language.
    pub fn set_date_language(&self, code: Option<String>) -> Result<(), BridgeError> {
        self.lock()?.set_date_language(code.as_deref()).map_err(|message| BridgeError::Edit { message })
    }

    /// Today in `format` (or the current pattern) with `language`'s names (or the current one).
    pub fn today_text(&self, format: Option<String>, language: Option<String>) -> Result<String, BridgeError> {
        self.lock()?.today_text(format.as_deref(), language.as_deref()).map_err(|message| BridgeError::Edit { message })
    }

    /// Reading colours for one document; returns whether anything changed (redraw then).
    pub fn set_reading_colors(&self, document: u64, colors: Option<ReadingColorsInfo>) -> Result<bool, BridgeError> {
        let colors = ReadingColors {
            params: colors.map(|c| pdfcraft_render::ReadingParams {
                text: rgb(c.text),
                background: rgb(c.background),
                only_black: c.only_black,
                line_art: c.line_art,
            }),
        };
        Ok(self.lock()?.set_reading_colors(doc(document), colors))
    }
}

// MARK: - Notices: file changed on disk, repairs, render warnings

#[derive(Clone, Debug, uniffi::Record)]
pub struct DocumentNotices {
    /// The file was damaged and has been repaired (Repaired notice).
    pub repaired: bool,
    pub warnings: Vec<String>,
    /// The document is secured or has fields, so the Repaired notice offers no Details button.
    pub has_fields_or_security: bool,
}

#[uniffi::export]
impl Engine {
    pub fn document_notices(&self, document: u64) -> Result<DocumentNotices, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(DocumentNotices {
            repaired: !d.repair_log().is_empty(),
            warnings: d.info.warnings.clone(),
            has_fields_or_security: !d.form.is_empty() || d.security_summary().is_some(),
        })
    }

    /// The file at the document's path differs from what was last opened or saved (so it was
    /// changed by another program, not by our own save). `false` without a path or file.
    pub fn disk_differs(&self, document: u64) -> Result<bool, BridgeError> {
        let (path, saved) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            (d.path.clone(), d.saved_bytes())
        };
        let Some(path) = path else { return Ok(false) };
        match std::fs::read(&path) {
            Ok(bytes) => Ok(bytes.as_slice() != saved.as_slice()),
            Err(_) => Ok(false),
        }
    }

    /// Reload: open the file as it is on disk in the document's place (same id, tab and path;
    /// unsaved changes and the undo history go).
    pub fn reload_from_disk(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        let path = {
            let session = self.lock()?;
            session.get(doc(document)).ok_or(BridgeError::NoDocument)?.path.clone()
        };
        let path = path.ok_or_else(|| BridgeError::Io { message: "The document has no file to reload.".into() })?;
        let bytes = std::fs::read(&path).map_err(|e| BridgeError::Io { message: e.to_string() })?;
        self.lock()?.reload(doc(document), Arc::new(bytes)).map_err(|e| BridgeError::Open { message: e.to_string() })?;
        self.summary_of(document)
    }
}

// MARK: - Crash recovery

#[derive(Clone, Debug, uniffi::Record)]
pub struct RecoverySnapshotInfo {
    pub document: u64,
    pub name: String,
    pub path: Option<String>,
    pub bytes: Vec<u8>,
    pub encrypted: bool,
}

#[uniffi::export]
impl Engine {
    /// The recovery file of `document` could not be written: offer its snapshot again next time.
    pub fn autosave_failed(&self, document: u64) -> Result<(), BridgeError> {
        self.lock()?.autosave_failed(doc(document));
        Ok(())
    }

    /// Documents changed since the last call, with their working file, for the recovery store.
    pub fn autosave_snapshots(&self) -> Result<Vec<RecoverySnapshotInfo>, BridgeError> {
        // Copied after the lock is released: a snapshot is the size of the document.
        let snapshots = self.lock()?.autosave_snapshots();
        Ok(snapshots
            .into_iter()
            .map(|s| RecoverySnapshotInfo { document: s.doc.0, name: s.name, path: s.path, bytes: s.bytes.as_ref().clone(), encrypted: s.encrypted })
            .collect())
    }

    /// Open a recovered file: it has unsaved changes and saves to `path`, as when the session ended.
    pub fn open_recovered(&self, name: String, bytes: Vec<u8>, path: Option<String>, password: Option<String>) -> Result<DocumentSummary, BridgeError> {
        let id = {
            let mut session = self.lock()?;
            let id = session.open(name, None, Arc::new(bytes), password.as_deref()).map_err(|e| match e {
                pdfcraft_render::OpenError::NeedsPassword => BridgeError::PasswordRequired,
                pdfcraft_render::OpenError::WrongPassword => BridgeError::WrongPassword,
                other => BridgeError::Open { message: other.to_string() },
            })?;
            session.mark_recovered(id, path);
            id
        };
        self.summary_of(id.0)
    }
}

#[cfg(test)]
mod tests;
