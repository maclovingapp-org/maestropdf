//! Organize pages and page commands: the organize grid, the Organize pages panel and every
//! `page.*` command with its dialog (upstream `canvas/organize.rs`, `panels/organize_panel.rs`,
//! `workflows/files.rs`, `dialogs.rs`, `dialogs/pageboxes.rs`, `canvas/crop.rs`).
//!
//! Edits go through `Session::apply` exactly as the egui frontend queues them, so they refuse and
//! undo the same way, and return a fresh [`DocumentSummary`].

use std::collections::{BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use pdfcraft_engine::{BoxSpec, Edit, FieldConflicts, LabelStyle, PageBox, PageOrientation, PageParity, SplitBy, TabOrder};

use crate::{BridgeError, DocumentSummary, Engine, doc};

// MARK: - Types crossing the boundary

/// One of a page's five boxes (Set Page Boxes).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageBoxKind {
    Media,
    Crop,
    Bleed,
    Trim,
    Art,
}

impl From<PageBoxKind> for PageBox {
    fn from(k: PageBoxKind) -> Self {
        match k {
            PageBoxKind::Media => PageBox::Media,
            PageBoxKind::Crop => PageBox::Crop,
            PageBoxKind::Bleed => PageBox::Bleed,
            PageBoxKind::Trim => PageBox::Trim,
            PageBoxKind::Art => PageBox::Art,
        }
    }
}

/// A page's media, crop, bleed, trim and art boxes in user space, each `[x0, y0, x1, y1]`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PageBoxSet {
    pub media: Vec<f64>,
    pub crop: Vec<f64>,
    pub bleed: Vec<f64>,
    pub trim: Vec<f64>,
    pub art: Vec<f64>,
}

/// Number pages ▸ Style.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageLabelStyle {
    Decimal,
    LowerRoman,
    UpperRoman,
    LowerAlpha,
    UpperAlpha,
    None,
}

impl From<PageLabelStyle> for LabelStyle {
    fn from(s: PageLabelStyle) -> Self {
        match s {
            PageLabelStyle::Decimal => LabelStyle::Decimal,
            PageLabelStyle::LowerRoman => LabelStyle::LowerRoman,
            PageLabelStyle::UpperRoman => LabelStyle::UpperRoman,
            PageLabelStyle::LowerAlpha => LabelStyle::LowerAlpha,
            PageLabelStyle::UpperAlpha => LabelStyle::UpperAlpha,
            PageLabelStyle::None => LabelStyle::None,
        }
    }
}

/// Page Properties ▸ Tab Order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageTabOrder {
    Row,
    Column,
    Structure,
    Annotations,
}

impl From<PageTabOrder> for TabOrder {
    fn from(o: PageTabOrder) -> Self {
        match o {
            PageTabOrder::Row => TabOrder::Row,
            PageTabOrder::Column => TabOrder::Column,
            PageTabOrder::Structure => TabOrder::Structure,
            PageTabOrder::Annotations => TabOrder::Annotations,
        }
    }
}

impl From<TabOrder> for PageTabOrder {
    fn from(o: TabOrder) -> Self {
        match o {
            TabOrder::Row => PageTabOrder::Row,
            TabOrder::Column => PageTabOrder::Column,
            TabOrder::Structure => PageTabOrder::Structure,
            TabOrder::Annotations => PageTabOrder::Annotations,
        }
    }
}

/// Even/odd page filter (Rotate Pages, the Select pages menu).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageParityFilter {
    Both,
    Even,
    Odd,
}

/// Orientation filter, as displayed (Rotate Pages, the Select pages menu).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PageOrientationFilter {
    Both,
    Landscape,
    Portrait,
}

/// How Split document divides the file.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SplitMethod {
    /// Every `every` pages.
    PageCount { every: u32 },
    /// Before each of these 0-based pages.
    Before { pages: Vec<u32> },
    /// Parts of at most this many bytes.
    FileSize { max_bytes: u64 },
    /// At each top-level bookmark, files named after them.
    Bookmarks,
}

/// A top-level bookmark as a split point.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct BookmarkSplit {
    /// 0-based first page of the part.
    pub page: u32,
    pub title: String,
}

/// What Insert pages from a file did.
#[derive(Clone, Debug, uniffi::Record)]
pub struct InsertOutcome {
    pub summary: DocumentSummary,
    /// 0-based index of the first inserted page.
    pub first: u32,
    /// Pages inserted, over every file.
    pub count: u32,
    /// Files that couldn't be used, each with its reason, ready to show.
    pub errors: Vec<String>,
}

/// What writing files into a folder did (Split, Extract as separate files).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WrittenFiles {
    pub count: u32,
    pub directory: String,
}

/// Copied or cut pages (Organize ▸ Copy / Cut), for Paste. Holds the document's working file as
/// it was when copied, so later edits to it don't change what is pasted.
#[derive(uniffi::Object)]
pub struct PageClip {
    from: u64,
    name: String,
    bytes: Arc<Vec<u8>>,
    pages: Vec<usize>,
}

#[uniffi::export]
impl PageClip {
    /// How many pages were copied.
    pub fn page_count(&self) -> u32 {
        to_u32(self.pages.len())
    }

    /// The document they came from.
    pub fn source_document(&self) -> u64 {
        self.from
    }
}

// MARK: - Helpers

fn to_u32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn pages_of(pages: &[u32]) -> Vec<usize> {
    pages.iter().map(|p| *p as usize).collect()
}

fn io(e: impl std::fmt::Display) -> BridgeError {
    BridgeError::Io { message: e.to_string() }
}

fn invalid(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

/// The name without a trailing `.pdf` (any case).
pub(crate) fn strip_pdf(name: &str) -> &str {
    name.len().checked_sub(4).and_then(|i| name.get(i..).filter(|ext| ext.eq_ignore_ascii_case(".pdf")).and(name.get(..i))).unwrap_or(name)
}

/// `name` made safe as a file name: no path separators, reserved or control characters, no
/// trailing dots or spaces, no `.pdf` (added back on writing), at most 200 bytes. Empty when
/// nothing usable is left (upstream `file_stem_from_user`).
pub(crate) fn file_stem_from_user(name: &str) -> String {
    let name = strip_pdf(name.trim());
    let cleaned: String =
        name.chars().map(|c| if c.is_control() || matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') { '_' } else { c }).collect();
    let mut end = cleaned.len().min(200);
    while !cleaned.is_char_boundary(end) {
        end -= 1;
    }
    let cleaned = cleaned.get(..end).unwrap_or_default();
    let stem = cleaned.trim().trim_end_matches(['.', ' ']).trim_start();
    let device = stem.split('.').next().unwrap_or_default().to_ascii_uppercase();
    let reserved = matches!(device.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || (device.len() == 4
            && (device.starts_with("COM") || device.starts_with("LPT"))
            && device.as_bytes().get(3).is_some_and(|d| (b'1'..=b'9').contains(d)));
    if reserved { format!("_{stem}") } else { stem.to_string() }
}

/// A name directly inside a folder: not empty, no separators, not ending in a dot or space.
fn is_plain_file_name(name: &str) -> bool {
    !(name.is_empty() || name.ends_with(['.', ' ']) || name.contains(['/', '\\']) || name == "." || name == "..")
}

/// Write each file into `dir` (through a temporary file renamed into place). Nothing is written
/// when a name is not a plain file name.
fn write_files(dir: &str, named: &[(String, Arc<Vec<u8>>)]) -> Result<WrittenFiles, BridgeError> {
    if let Some((name, _)) = named.iter().find(|(name, _)| !is_plain_file_name(name)) {
        return Err(io(format!("Couldn't write {name}: the name is not a plain file name")));
    }
    let dir_path = PathBuf::from(dir);
    for (name, bytes) in named {
        let target = dir_path.join(name);
        let temp = dir_path.join(format!(".{name}.maestro-tmp"));
        std::fs::write(&temp, bytes.as_slice()).map_err(|e| io(format!("Couldn't write {name}: {e}")))?;
        if let Err(e) = std::fs::rename(&temp, &target) {
            let _ = std::fs::remove_file(&temp);
            return Err(io(format!("Couldn't write {name}: {e}")));
        }
    }
    Ok(WrittenFiles { count: to_u32(named.len()), directory: dir.to_owned() })
}

fn read_file(path: &str) -> Result<(String, Arc<Vec<u8>>), BridgeError> {
    let bytes = std::fs::read(path).map_err(io)?;
    let name = Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.to_owned());
    Ok((name, Arc::new(bytes)))
}

/// Parse the Organize "Pages selected" field: "1, 12, 16-18" → sorted unique 0-based pages.
/// Blank clears the selection. Bounded in input and expansion (upstream `page_selection_ui::parse`).
fn parse_selection(text: &str, count: usize) -> Result<Vec<usize>, String> {
    let not_a_page = |t: &str| format!("{t:?} is not a page number or label");
    if text.len() > 16_384 {
        return Err(not_a_page(&text.chars().take(80).collect::<String>()));
    }
    if text.trim().is_empty() {
        return Ok(Vec::new());
    }
    let mut pages = BTreeSet::new();
    let mut budget = 1_000_000usize;
    let number = |token: &str| -> Result<usize, String> {
        let t = token.trim();
        let n = if !t.is_empty() && t.bytes().all(|b| b.is_ascii_digit()) { t.parse::<usize>().ok() } else { None };
        let n = n.ok_or_else(|| not_a_page(token))?;
        if n == 0 || n > count { Err(format!("page {n} is out of range (1–{count})")) } else { Ok(n - 1) }
    };
    for part in text.split([',', ';']).map(str::trim) {
        let (a, b) = if let Some((a, b)) = part.split_once('-') {
            (number(a)?, number(b)?)
        } else {
            let p = number(part)?;
            (p, p)
        };
        let (a, b) = (a.min(b), a.max(b));
        let size = b.saturating_sub(a).saturating_add(1);
        budget = budget.checked_sub(size).ok_or_else(|| not_a_page(part))?;
        pages.extend(a..=b);
    }
    Ok(pages.into_iter().collect())
}

fn format_selection(pages: &BTreeSet<usize>) -> String {
    let mut parts = Vec::new();
    let mut it = pages.iter().copied().peekable();
    while let Some(first) = it.next() {
        let mut last = first;
        while it.peek().is_some_and(|p| last.checked_add(1) == Some(*p)) {
            if let Some(next) = it.next() {
                last = next;
            }
        }
        let first = first.saturating_add(1);
        let last = last.saturating_add(1);
        parts.push(if first == last { first.to_string() } else { format!("{first}-{last}") });
    }
    parts.join(", ")
}

// MARK: - Free functions (no document)

/// Parse the Organize "Pages selected" field. Errors are English, ready to show.
#[uniffi::export]
pub fn parse_page_selection(text: String, page_count: u32) -> Result<Vec<u32>, BridgeError> {
    parse_selection(&text, page_count as usize).map(|p| p.into_iter().map(to_u32).collect()).map_err(invalid)
}

/// The "Pages selected" text for 0-based pages: "1, 12, 16-18".
#[uniffi::export]
pub fn format_page_selection(pages: Vec<u32>) -> String {
    format_selection(&pages.into_iter().map(|p| p as usize).collect())
}

/// Extract pages ▸ Pages: typed 1-based ranges ("1-5, 8") in the order typed, without repeats.
/// Empty text means the selection, which the caller passes in `selected`.
#[uniffi::export]
pub fn parse_extract_pages(text: String, selected: Vec<u32>, page_count: u32) -> Result<Vec<u32>, BridgeError> {
    if text.trim().is_empty() {
        return Ok(selected);
    }
    match pdfcraft_engine::print::select_pages(page_count as usize, Some(&text), &[], pdfcraft_engine::print::Subset::All, false) {
        Ok(p) if p.is_empty() => Err(invalid("No pages selected")),
        Ok(p) => {
            let mut seen = HashSet::new();
            Ok(p.into_iter().filter(|page| seen.insert(*page)).map(to_u32).collect())
        }
        Err(e) => Err(invalid(e.to_string())),
    }
}

/// How page `n` is labelled in `style` (Number pages preview), without the prefix.
#[uniffi::export]
pub fn format_page_label(style: PageLabelStyle, n: u32) -> String {
    LabelStyle::from(style).format(n)
}

/// The page ranges a split by page count or before pages makes: the number of files.
#[uniffi::export]
pub fn split_file_count(page_count: u32, method: SplitMethod) -> Option<u32> {
    let n = page_count as usize;
    let by = match method {
        SplitMethod::PageCount { every } => SplitBy::PageCount((every as usize).max(1)),
        SplitMethod::Before { pages } => SplitBy::Before(pages_of(&pages)),
        SplitMethod::FileSize { .. } | SplitMethod::Bookmarks => return None,
    };
    Some(to_u32(pdfcraft_engine::split_ranges(n, &by).len()))
}

/// A file name as Extract writes it (no `.pdf`), or empty when nothing usable is left.
#[uniffi::export]
pub fn file_stem_for_name(name: String) -> String {
    file_stem_from_user(&name)
}

// MARK: - Engine calls

impl Engine {
    fn organize_apply_edit(&self, document: u64, edit: Edit) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), edit)?;
        self.summary_of(document)
    }

    fn doc_name(&self, document: u64) -> Result<String, BridgeError> {
        let session = self.lock()?;
        Ok(session.get(doc(document)).ok_or(BridgeError::NoDocument)?.name.clone())
    }
}

#[uniffi::export]
impl Engine {
    /// Page changes (insert, delete, rotate, move, extract) are allowed.
    pub fn allows_assembly(&self, document: u64) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        Ok(session.get(doc(document)).ok_or(BridgeError::NoDocument)?.allows_assembly())
    }

    /// A counter that changes with every edit.
    pub fn edit_generation(&self, document: u64) -> Result<u64, BridgeError> {
        let session = self.lock()?;
        Ok(session.get(doc(document)).ok_or(BridgeError::NoDocument)?.edit_generation())
    }

    /// Rotate `pages` (0-based) by `degrees` clockwise (negative is counterclockwise).
    pub fn rotate_pages(&self, document: u64, pages: Vec<u32>, degrees: i64) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::RotatePages { pages: pages_of(&pages), degrees })
    }

    /// Rotate Pages dialog: the pages of `pages` that pass the filters, rotated. Errors with
    /// "No pages match those choices" when none do.
    pub fn rotate_filtered_pages(
        &self,
        document: u64,
        pages: Vec<u32>,
        degrees: i64,
        parity: PageParityFilter,
        orientation: PageOrientationFilter,
    ) -> Result<DocumentSummary, BridgeError> {
        let chosen = self.filter_pages(document, pages, parity, orientation)?;
        if chosen.is_empty() {
            return Err(invalid("No pages match those choices"));
        }
        self.rotate_pages(document, chosen, degrees)
    }

    /// The pages of `pages` that pass the parity and orientation filters.
    pub fn filter_pages(
        &self,
        document: u64,
        pages: Vec<u32>,
        parity: PageParityFilter,
        orientation: PageOrientationFilter,
    ) -> Result<Vec<u32>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let parity = match parity {
            PageParityFilter::Both => PageParity::Both,
            PageParityFilter::Even => PageParity::Even,
            PageParityFilter::Odd => PageParity::Odd,
        };
        let orientation = match orientation {
            PageOrientationFilter::Both => PageOrientation::Both,
            PageOrientationFilter::Landscape => PageOrientation::Landscape,
            PageOrientationFilter::Portrait => PageOrientation::Portrait,
        };
        Ok(pdfcraft_engine::filter_pages(&d.info, &pages_of(&pages), parity, orientation).into_iter().map(to_u32).collect())
    }

    pub fn delete_pages(&self, document: u64, pages: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::DeletePages { pages: pages_of(&pages) })
    }

    /// Move `pages` so the first lands at `to` (counted without the moving pages).
    pub fn move_pages(&self, document: u64, pages: Vec<u32>, to: u32) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::MovePages { pages: pages_of(&pages), to: to as usize })
    }

    /// Reverse `pages` among the positions they occupy.
    pub fn reverse_pages(&self, document: u64, pages: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::ReversePages { pages: pages_of(&pages) })
    }

    /// Copies of `pages` at `at` (the page order as it is now), or after the last of them.
    pub fn duplicate_pages(&self, document: u64, pages: Vec<u32>, at: Option<u32>) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::DuplicatePages { pages: pages_of(&pages), at: at.map(|a| a as usize) })
    }

    /// A blank page after page `after` (0-based), the size of that page's crop box.
    pub fn insert_blank_page(&self, document: u64, after: u32) -> Result<DocumentSummary, BridgeError> {
        let (w, h) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let crop = d.info.pages.get(after as usize).map_or([0.0, 0.0, 612.0, 792.0], |p| p.crop);
            (f64::from((crop[2] - crop[0]).abs().max(1.0)), f64::from((crop[3] - crop[1]).abs().max(1.0)))
        };
        self.organize_apply_edit(document, Edit::InsertBlankPage { at: (after as usize).saturating_add(1), width: w, height: h })
    }

    /// Insert every page of each file (PDF, image or text, converted), in order, at `at`.
    /// A file that can't be used is skipped and named in `errors`.
    pub fn insert_pages_from_files(&self, document: u64, paths: Vec<String>, at: u32) -> Result<InsertOutcome, BridgeError> {
        let count = self.summary_of(document)?.pages.len();
        let start = (at as usize).min(count);
        let mut next = start;
        let mut errors = Vec::new();
        for path in paths {
            let (name, bytes) = match read_file(&path) {
                Ok(file) => file,
                Err(e) => {
                    let name = Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                    errors.push(format!("Couldn't read {name}: {e}"));
                    continue;
                }
            };
            let mut session = self.lock()?;
            match session.insert_source(doc(document), &name, &bytes) {
                Ok((pages, pdf)) => {
                    let edit = Edit::InsertPagesFrom { name: name.clone(), bytes: pdf, pages: None, at: next, field_conflicts: FieldConflicts::Rename };
                    match session.apply(doc(document), edit) {
                        Ok(()) => next = next.saturating_add(pages),
                        Err(e) => errors.push(e.to_string()),
                    }
                }
                Err(e) => errors.push(e.to_string()),
            }
        }
        Ok(InsertOutcome { summary: self.summary_of(document)?, first: to_u32(start), count: to_u32(next - start), errors })
    }

    /// The number of pages of a file chosen for Replace Pages in `document`.
    pub fn page_count_of_file(&self, document: u64, path: String) -> Result<u32, BridgeError> {
        let (name, bytes) = read_file(&path)?;
        Ok(to_u32(self.lock()?.replace_source(doc(document), &name, &bytes)?))
    }

    /// Replace the content of `pages` with `source_pages` (0-based) of the PDF at `path`; the
    /// pages' links, comments, form fields and bookmarks stay.
    pub fn replace_pages(&self, document: u64, pages: Vec<u32>, path: String, source_pages: Vec<u32>) -> Result<DocumentSummary, BridgeError> {
        let (name, bytes) = read_file(&path)?;
        self.organize_apply_edit(document, Edit::ReplacePages { pages: pages_of(&pages), name, bytes, src_pages: pages_of(&source_pages) })
    }

    /// Copy (or, with `cut`, cut) `pages` for Paste. Cutting every page is refused.
    pub fn copy_pages(&self, document: u64, pages: Vec<u32>, cut: bool) -> Result<Arc<PageClip>, BridgeError> {
        let clip = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            if cut && pages.len() >= d.info.pages.len() {
                return Err(invalid("A document needs at least one page: copy instead"));
            }
            PageClip { from: document, name: d.name.clone(), bytes: d.bytes.clone(), pages: pages_of(&pages) }
        };
        if cut {
            self.lock()?.apply(doc(document), Edit::DeletePages { pages: clip.pages.clone() })?;
        }
        Ok(Arc::new(clip))
    }

    /// Insert copied pages at `at`. Into the document they came from, fields keep their names
    /// (a duplicate, or after Cut a move); into another, colliding fields are renamed.
    pub fn paste_pages(&self, document: u64, clip: Arc<PageClip>, at: u32) -> Result<DocumentSummary, BridgeError> {
        let field_conflicts = if clip.from == document { FieldConflicts::Merge } else { FieldConflicts::Rename };
        let edit =
            Edit::InsertPagesFrom { name: clip.name.clone(), bytes: clip.bytes.clone(), pages: Some(clip.pages.clone()), at: at as usize, field_conflicts };
        self.organize_apply_edit(document, edit)
    }

    /// Extract pages into a new, unsaved document; returns its summary. `name` is the name typed
    /// in the dialog (empty: the document's), as upstream names the tab.
    pub fn extract_pages_to_new_document(&self, document: u64, pages: Vec<u32>, name: String) -> Result<DocumentSummary, BridgeError> {
        let stem = strip_pdf(&self.doc_name(document)?).to_owned();
        let chosen = file_stem_from_user(&name);
        let renamed = !chosen.is_empty() && chosen != file_stem_from_user(&stem);
        let tab_name = if renamed { format!("{chosen}.pdf") } else { format!("{stem} (extract).pdf") };
        let id = {
            let mut session = self.lock()?;
            let bytes = session.extract(doc(document), &pages_of(&pages))?;
            session.open_new(tab_name, bytes).map_err(|e| BridgeError::Open { message: e.to_string() })?
        };
        self.summary_of(id.0)
    }

    /// Extract each page as its own file into `directory`: `<name> (page N).pdf`, or one page the
    /// user renamed as `<name>.pdf`.
    pub fn extract_pages_to_files(&self, document: u64, pages: Vec<u32>, name: String, directory: String) -> Result<WrittenFiles, BridgeError> {
        let stem = strip_pdf(&self.doc_name(document)?).to_owned();
        let chosen = file_stem_from_user(&name);
        let renamed = !chosen.is_empty() && chosen != file_stem_from_user(&stem);
        let base = if chosen.is_empty() { stem } else { chosen };
        let mut named = Vec::new();
        {
            let session = self.lock()?;
            for p in pages_of(&pages) {
                let bytes = session.extract(doc(document), &[p])?;
                let file = if renamed && pages.len() == 1 { format!("{base}.pdf") } else { format!("{base} (page {}).pdf", p + 1) };
                named.push((file, bytes));
            }
        }
        write_files(&directory, &named)
    }

    /// Top-level bookmarks as split points.
    pub fn bookmark_splits(&self, document: u64) -> Result<Vec<BookmarkSplit>, BridgeError> {
        Ok(self.lock()?.bookmark_splits(doc(document)).into_iter().map(|(page, title)| BookmarkSplit { page: to_u32(page), title }).collect())
    }

    /// Split the document and write the parts into `directory`, named
    /// `<name> (pages a-b).pdf`, `<name> (page a).pdf` or `<name> - <bookmark>.pdf`.
    pub fn split_document(&self, document: u64, method: SplitMethod, directory: String) -> Result<WrittenFiles, BridgeError> {
        let stem = strip_pdf(&self.doc_name(document)?).to_owned();
        let stem = if stem.is_empty() { "document".to_owned() } else { stem };
        let (parts, titles) = {
            let session = self.lock()?;
            let id = doc(document);
            match method {
                SplitMethod::PageCount { every } => (session.split(id, &SplitBy::PageCount((every as usize).max(1)))?, Vec::new()),
                SplitMethod::Before { pages } => (session.split(id, &SplitBy::Before(pages_of(&pages)))?, Vec::new()),
                SplitMethod::FileSize { max_bytes } => (session.split_by_size(id, usize::try_from(max_bytes).unwrap_or(usize::MAX))?, Vec::new()),
                SplitMethod::Bookmarks => {
                    let marks = session.bookmark_splits(id);
                    let cuts: Vec<usize> = marks.iter().map(|m| m.0).collect();
                    (session.split(id, &SplitBy::Before(cuts))?, marks)
                }
            }
        };
        let safe = |t: &str| t.chars().map(|c| if c.is_alphanumeric() || " -_.,()".contains(c) { c } else { '_' }).collect::<String>();
        let mut used = HashSet::new();
        let named: Vec<(String, Arc<Vec<u8>>)> = parts
            .into_iter()
            .map(|(a, b, bytes)| {
                let title = titles.iter().find(|(p, _)| *p + 1 == a).map(|(_, t)| safe(t));
                let name = match title {
                    Some(t) => format!("{stem} - {t}.pdf"),
                    None if a == b => format!("{stem} (page {a}).pdf"),
                    None => format!("{stem} (pages {a}-{b}).pdf"),
                };
                let mut unique = name.clone();
                let mut n = 1;
                while !used.insert(unique.to_lowercase()) {
                    n += 1;
                    unique = format!("{} ({n}).pdf", name.trim_end_matches(".pdf"));
                }
                (unique, bytes)
            })
            .collect();
        write_files(&directory, &named)
    }

    /// Every page's five boxes, for Set Page Boxes.
    pub fn page_boxes(&self, document: u64) -> Result<Vec<PageBoxSet>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d
            .page_boxes()
            .into_iter()
            .map(|[media, crop, bleed, trim, art]| PageBoxSet {
                media: media.to_vec(),
                crop: crop.to_vec(),
                bleed: bleed.to_vec(),
                trim: trim.to_vec(),
                art: art.to_vec(),
            })
            .collect())
    }

    /// Set Page Boxes: `which` box on `pages`, inset from the media box by `margins` (left,
    /// bottom, right, top, in points). All-zero margins reset a box other than the media box.
    pub fn set_page_box(&self, document: u64, pages: Vec<u32>, which: PageBoxKind, margins: Vec<f64>) -> Result<DocumentSummary, BridgeError> {
        let [l, b, r, t] = <[f64; 4]>::try_from(margins.as_slice()).map_err(|_| invalid("Four margins are needed"))?;
        let m = [l, b, r, t].map(|v| if v.is_finite() { v.max(0.0) } else { 0.0 });
        let spec = if m.iter().all(|v| *v == 0.0) && which != PageBoxKind::Media { BoxSpec::Remove } else { BoxSpec::Margins(m) };
        self.organize_apply_edit(document, Edit::SetPageBox { pages: pages_of(&pages), which: which.into(), spec })
    }

    /// The Crop tool: crop `page` to a rectangle given in page view points (y down, after the
    /// page's rotation, as the page is drawn), `[x0, y0, x1, y1]`.
    pub fn crop_page_to_view_rect(&self, document: u64, page: u32, rect: Vec<f32>) -> Result<DocumentSummary, BridgeError> {
        let [x0, y0, x1, y1] = <[f32; 4]>::try_from(rect.as_slice()).map_err(|_| invalid("A rectangle needs four numbers"))?;
        let user = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let p = d.info.pages.get(page as usize).ok_or_else(|| invalid("That page doesn't exist"))?;
            let a = p.view_to_user(x0, y0);
            let b = p.view_to_user(x1, y1);
            [a[0].min(b[0]), a[1].min(b[1]), a[0].max(b[0]), a[1].max(b[1])].map(f64::from)
        };
        if !user.iter().all(|v| v.is_finite()) {
            return Err(invalid("That rectangle is not on the page"));
        }
        self.organize_apply_edit(document, Edit::SetPageBox { pages: vec![page as usize], which: PageBox::Crop, spec: BoxSpec::Rect(user) })
    }

    /// Number pages: label `from..=to` (0-based) with `style`, `prefix`, starting at `first`.
    pub fn number_pages(
        &self,
        document: u64,
        from: u32,
        to: u32,
        style: PageLabelStyle,
        prefix: String,
        first: u32,
    ) -> Result<DocumentSummary, BridgeError> {
        let (from, to) = (from.min(to) as usize, from.max(to) as usize);
        self.organize_apply_edit(document, Edit::NumberPages { from, to, style: style.into(), prefix, first: first.max(1) })
    }

    /// Each page's tab order, in page order.
    pub fn tab_orders(&self, document: u64) -> Result<Vec<PageTabOrder>, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        Ok(d.tab_orders().into_iter().map(PageTabOrder::from).collect())
    }

    /// Page Properties ▸ Tab Order for `pages`.
    pub fn set_tab_order(&self, document: u64, pages: Vec<u32>, order: PageTabOrder) -> Result<DocumentSummary, BridgeError> {
        self.organize_apply_edit(document, Edit::SetTabOrder { pages: pages_of(&pages), order: order.into() })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selection_ranges_are_sorted_unique_and_bounded() {
        let pages = parse_selection("1,12,16-18,89,92,93,97,99", 100).unwrap();
        assert_eq!(pages, [0, 11, 15, 16, 17, 88, 91, 92, 96, 98]);
        assert_eq!(format_selection(&pages.into_iter().collect()), "1, 12, 16-18, 89, 92-93, 97, 99");
        assert_eq!(parse_selection("3-1,2", 3).unwrap(), [0, 1, 2]);
        assert!(parse_selection("  ", 0).unwrap().is_empty());
        for text in ["0", "101", "1,", "x", "1--3", "18446744073709551616", "1-100000000", "+3"] {
            assert!(parse_selection(text, 100).is_err(), "{text}");
        }
        assert!(parse_selection("1-1000000,1-1000000", 1_000_000).is_err());
    }

    #[test]
    fn file_stems_are_safe() {
        assert_eq!(file_stem_from_user(" report.PDF "), "report");
        assert_eq!(file_stem_from_user("a/b:c"), "a_b_c");
        assert_eq!(file_stem_from_user(".."), "");
        assert_eq!(file_stem_from_user("NUL"), "_NUL");
        assert_eq!(strip_pdf("x.pdf"), "x");
    }

    fn fixture() -> String {
        format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
    }

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("maestro-organize-unit-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn rotate_dialog_filters() {
        let engine = Engine::new();
        let d = engine.open_file(fixture(), None).unwrap();
        let all: Vec<u32> = (0..13).collect();
        let even = engine.filter_pages(d.id, all.clone(), PageParityFilter::Even, PageOrientationFilter::Both).unwrap();
        assert!(even.iter().all(|p| p % 2 == 1));
        let odd = engine.filter_pages(d.id, all.clone(), PageParityFilter::Odd, PageOrientationFilter::Both).unwrap();
        assert_eq!(even.len() + odd.len(), 13);
        let landscape = engine.filter_pages(d.id, all.clone(), PageParityFilter::Both, PageOrientationFilter::Landscape).unwrap();
        let portrait = engine.filter_pages(d.id, all.clone(), PageParityFilter::Both, PageOrientationFilter::Portrait).unwrap();
        assert_eq!(landscape.len() + portrait.len(), 13);
        let s = engine.rotate_filtered_pages(d.id, all, 180, PageParityFilter::Odd, PageOrientationFilter::Both).unwrap();
        assert_eq!(s.pages[0].rotation, (d.pages[0].rotation + 180) % 360);
        assert_eq!(s.pages[1].rotation, d.pages[1].rotation);
        assert!(engine.rotate_filtered_pages(d.id, vec![], 90, PageParityFilter::Both, PageOrientationFilter::Both).is_err());
    }

    #[test]
    fn split_counts_and_writes_parts() {
        assert_eq!(split_file_count(13, SplitMethod::PageCount { every: 5 }), Some(3));
        assert_eq!(split_file_count(13, SplitMethod::Before { pages: vec![3, 7] }), Some(3));
        assert_eq!(split_file_count(13, SplitMethod::Bookmarks), None);
        let engine = Engine::new();
        let d = engine.open_file(fixture(), None).unwrap();
        let dir = temp_dir("split");
        let written = engine.split_document(d.id, SplitMethod::PageCount { every: 5 }, dir.to_string_lossy().into()).unwrap();
        assert_eq!(written.count, 3);
        assert!(dir.join("showcase (pages 1-5).pdf").exists());
        assert!(dir.join("showcase (pages 11-13).pdf").exists());
        let by_size = engine.split_document(d.id, SplitMethod::FileSize { max_bytes: 1 }, dir.to_string_lossy().into()).unwrap();
        assert_eq!(by_size.count, 13);
        let _ = engine.bookmark_splits(d.id).unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn page_boxes_crop_and_reset() {
        let engine = Engine::new();
        let d = engine.open_file(fixture(), None).unwrap();
        let boxes = engine.page_boxes(d.id).unwrap();
        assert_eq!(boxes.len(), 13);
        assert_eq!(boxes[0].media.len(), 4);
        let w = d.pages[0].width;
        let s = engine.set_page_box(d.id, vec![0], PageBoxKind::Crop, vec![36.0, 36.0, 36.0, 36.0]).unwrap();
        assert!((s.pages[0].width - (w - 72.0)).abs() < 1.0, "{} vs {}", s.pages[0].width, w);
        let s = engine.set_page_box(d.id, vec![0], PageBoxKind::Crop, vec![0.0; 4]).unwrap();
        assert!((s.pages[0].width - w).abs() < 1.0);
        let s = engine.crop_page_to_view_rect(d.id, 0, vec![10.0, 10.0, 110.0, 210.0]).unwrap();
        assert!((s.pages[0].width - 100.0).abs() < 1.0);
        assert!((s.pages[0].height - 200.0).abs() < 1.0);
        assert!(engine.set_page_box(d.id, vec![0], PageBoxKind::Crop, vec![1.0]).is_err());
    }

    #[test]
    fn number_pages_and_tab_order() {
        let engine = Engine::new();
        let d = engine.open_file(fixture(), None).unwrap();
        let s = engine.number_pages(d.id, 0, 2, PageLabelStyle::LowerRoman, "P-".into(), 1).unwrap();
        assert_eq!(s.pages[0].label, "P-i");
        assert_eq!(s.pages[2].label, "P-iii");
        assert_eq!(format_page_label(PageLabelStyle::UpperAlpha, 3), "C");
        let orders = engine.tab_orders(d.id).unwrap();
        assert_eq!(orders.len(), 13);
        engine.set_tab_order(d.id, vec![0], PageTabOrder::Column).unwrap();
        assert_eq!(engine.tab_orders(d.id).unwrap()[0], PageTabOrder::Column);
    }

    #[test]
    fn selection_text_round_trips() {
        assert_eq!(parse_page_selection("1, 3-4".into(), 13).unwrap(), vec![0, 2, 3]);
        assert_eq!(format_page_selection(vec![0, 2, 3]), "1, 3-4");
        assert!(parse_page_selection("14".into(), 13).is_err());
        assert_eq!(parse_extract_pages(String::new(), vec![4], 13).unwrap(), vec![4]);
        assert_eq!(parse_extract_pages("3-1, 2".into(), vec![], 13).unwrap(), vec![2, 1, 0]);
        assert!(parse_extract_pages("99".into(), vec![], 13).is_err());
    }
}
