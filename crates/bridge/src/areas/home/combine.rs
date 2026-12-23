//! The Combine files list (`workflows/combine_ui/*`, `workflows/combine_grid.rs`): the files to
//! combine, in order, each with the pages to take, what stops it being combined, and the undo
//! history of the list. The app draws it (list or grid) and sends the user's actions here.

use std::cmp::Ordering;
use std::collections::{BTreeSet, HashMap};
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

use pdfcraft_engine::SourceProblem;
use pdfcraft_render::{PageRenderer, RenderConfig, RenderRequest};

use super::unix_seconds;
use crate::{BridgeError, DocumentSummary, Engine, RenderedImage, doc};

/// Undo steps kept for the list.
const HISTORY: usize = 100;
/// Files found in a folder are added up to this many at a time.
const MAX_FOLDER_FILES: usize = 1000;
/// How deep "Add folder and subfolders" looks.
const MAX_FOLDER_DEPTH: usize = 16;
/// The most pages one file can be spread out into in the grid.
pub const MAX_EXPAND: usize = 2000;
/// The longest side of a thumbnail, in pixels.
const MAX_THUMB_SIDE: f32 = 2048.0;

/// A column of the list: what it shows and what it sorts by.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CombineSortKey {
    Name,
    Pages,
    Size,
    Modified,
    Warnings,
}

/// Which password a protected file still needs before it can be combined.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CombineLock {
    /// The password that opens it.
    Open,
    /// It opens, but only its permissions (owner) password allows copying its pages.
    Permissions,
}

/// A page's displayed size in points.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct PageSizePt {
    pub width: f32,
    pub height: f32,
}

/// One entry of the list, as the app shows it.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CombineRow {
    pub id: u64,
    /// The file it is (part of): entries a file is split into share it.
    pub group: u64,
    pub name: String,
    /// The file's page count.
    pub pages: u32,
    /// The pages to take ("" = all).
    pub range: String,
    /// How many pages the range takes, or why it can't be used.
    pub taken: Option<u32>,
    pub range_error: Option<String>,
    /// The first page (0-based) the range takes: the page the grid shows.
    pub first_page: Option<u32>,
    pub size: u64,
    /// Seconds since 1970, when known.
    pub modified: Option<i64>,
    pub problem: Option<String>,
    pub lock: Option<CombineLock>,
    /// Blocking problems (red), then warnings, as the Warnings column lists them.
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
    /// The notes alone (the card badge), without the duplicate and field warnings.
    pub notes: Vec<String>,
    pub twice: bool,
    pub selected: bool,
    pub unreadable: bool,
    pub expandable: bool,
    pub expanded: bool,
    /// Unlocked, readable and measured: it can be shown large.
    pub previewable: bool,
    pub page_sizes: Vec<PageSizePt>,
    /// The pages (0-based) the range takes, in order.
    pub pages_taken: Vec<u32>,
}

/// An expanded file's page card in the grid.
#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct GridPage {
    /// Its place among the pages the file adds.
    pub nth: u32,
    /// The page (0-based, in the file).
    pub page: u32,
    /// How many pages the file adds.
    pub of: u32,
}

/// One place in the grid: a file's card or one of an expanded file's pages.
#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct GridCell {
    pub file_index: u32,
    pub file_id: u64,
    pub page: Option<GridPage>,
    pub selected: bool,
    /// For a drop before this place: the file gap (0 = before the first file) and the page gap.
    pub file_gap: u32,
    pub page_gap: u32,
}

/// Everything the Combine page shows.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CombineState {
    pub rows: Vec<CombineRow>,
    pub cells: Vec<GridCell>,
    /// A drop after the last place.
    pub end_file_gap: u32,
    pub end_page_gap: u32,
    pub selected_count: u32,
    pub selected_pages_count: u32,
    pub sort_key: Option<CombineSortKey>,
    pub sort_ascending: bool,
    pub can_undo: bool,
    pub can_redo: bool,
    pub can_move_up: bool,
    pub can_move_down: bool,
    pub locked_selected: bool,
    pub can_expand_all: bool,
    pub can_collapse_all: bool,
    /// Why Combine can't run yet.
    pub blocker: Option<String>,
    /// Files (a file split into parts counts once), pages taken, and their size in bytes.
    pub file_count: u32,
    pub page_total: u64,
    pub size_total: u64,
    pub attention: u32,
    pub revision: u64,
    /// The file the keyboard last moved to (for the grid to scroll to it).
    pub cursor: Option<u64>,
}

/// A file arriving in the list from a path.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CombineIncoming {
    pub name: String,
    pub bytes: Vec<u8>,
    pub modified: Option<i64>,
}

/// What combining made.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CombineResult {
    pub document: DocumentSummary,
    /// "Combined {n} files".
    pub files: u32,
}

/// A file that can't be read, for "Leave out files that can't be read?".
#[derive(Clone, Debug, uniffi::Record)]
pub struct LeftOutFile {
    pub name: String,
    pub why: String,
}

#[derive(Clone, Debug)]
struct Assessed {
    pages: usize,
    sizes: Arc<[(f32, f32)]>,
    problem: Option<String>,
    lock: Option<CombineLock>,
    notes: Vec<String>,
}

enum AssessError {
    WrongPassword,
    Unreadable(String),
}

fn assess(bytes: &Arc<Vec<u8>>, password: Option<&str>) -> Result<Assessed, AssessError> {
    let check = pdfcraft_engine::combine_source_check(bytes, password);
    if check == Err(SourceProblem::WrongPassword) {
        return Err(AssessError::WrongPassword);
    }
    let info = pdfcraft_render::inspect(bytes.clone(), password);
    if let (Err(SourceProblem::Unreadable(e)), Err(_)) = (&check, &info) {
        return Err(AssessError::Unreadable(e.clone()));
    }
    let info = info.ok();
    let pages = match &info {
        Some(i) => i.pages.len(),
        None => pdfcraft_engine::source_page_count(bytes, password).unwrap_or(0),
    };
    let sizes: Arc<[(f32, f32)]> = match &info {
        Some(i) => i.pages.iter().map(|p| (p.width, p.height)).collect(),
        None => Arc::from(Vec::new()),
    };
    let encrypted = password.is_some() || info.as_ref().is_some_and(|i| i.encrypted);
    let warnings = info.map(|i| i.warnings).unwrap_or_default();
    let (problem, lock) = match check {
        Ok(()) => (None, None),
        Err(SourceProblem::Password) => (Some("Password-protected".to_string()), Some(CombineLock::Open)),
        Err(SourceProblem::WrongPassword) => return Err(AssessError::WrongPassword),
        Err(SourceProblem::NotPermitted) if password.is_some() => (
            Some("Opened, but its security settings don't allow combining. Enter the permissions password.".to_string()),
            Some(CombineLock::Permissions),
        ),
        Err(SourceProblem::NotPermitted) => (Some("Its security settings don't allow copying pages".to_string()), Some(CombineLock::Permissions)),
        Err(SourceProblem::Unreadable(e)) => (Some(format!("Can't be read: {e}")), None),
    };
    let mut notes = Vec::new();
    if encrypted && problem.is_none() {
        notes.push(if password.is_some() {
            "Unlocked: the combined file won't be password-protected".to_string()
        } else {
            "Protected: the combined file won't keep its security settings".to_string()
        });
    }
    notes.extend(warnings.into_iter().take(5));
    Ok(Assessed { pages, sizes, problem, lock, notes })
}

/// A new value for [`File::auth`], never reused.
fn next_auth() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

#[derive(Clone, Debug)]
struct File {
    id: u64,
    group: u64,
    name: String,
    bytes: Arc<Vec<u8>>,
    /// The file as added (an image or text file before conversion).
    source: Arc<Vec<u8>>,
    pages: usize,
    sizes: Arc<[(f32, f32)]>,
    auth: u64,
    range: String,
    modified: Option<i64>,
    problem: Option<String>,
    lock: Option<CombineLock>,
    password: Option<String>,
    notes: Vec<String>,
    origin_note: Option<String>,
    open_doc: Option<u64>,
}

impl File {
    fn take(&mut self, a: Assessed, password: Option<String>) {
        self.pages = a.pages;
        self.sizes = a.sizes;
        self.problem = a.problem;
        self.lock = a.lock;
        self.password = password;
        self.auth = next_auth();
        self.notes = self.origin_note.iter().cloned().chain(a.notes).collect();
    }

    fn unreadable(&self) -> bool {
        self.problem.is_some() && self.lock.is_none()
    }

    /// Every page (0-based) the range takes, in its order.
    fn pages_taken(&self) -> Result<Vec<usize>, String> {
        if self.range.trim().is_empty() {
            return Ok((0..self.pages).collect());
        }
        match pdfcraft_engine::print::select_pages(self.pages, Some(&self.range), &[], pdfcraft_engine::print::Subset::All, false) {
            Ok(p) if p.is_empty() => Err("No pages selected".to_string()),
            Ok(p) => Ok(p),
            Err(e) => Err(e.to_string()),
        }
    }

    /// The number of pages the range takes and the first of them, or why it is wrong.
    fn selection(&self) -> Result<(usize, usize), String> {
        if self.range.trim().is_empty() {
            return Ok((self.pages, 0));
        }
        let pages = self.pages_taken()?;
        match pages.first() {
            Some(first) => Ok((pages.len(), *first)),
            None => Err("No pages selected".to_string()),
        }
    }

    fn severity(&self) -> u8 {
        if self.problem.is_some() || self.selection().is_err() {
            0
        } else if !self.notes.is_empty() {
            1
        } else {
            2
        }
    }

    fn expandable(&self) -> bool {
        self.lock.is_none() && self.problem.is_none() && self.selection().is_ok_and(|(k, _)| k > 1 && k <= MAX_EXPAND)
    }

    /// The pages an expanded file shows; `None` when it can't be shown as its pages.
    fn pages_shown(&self) -> Option<Vec<usize>> {
        if self.lock.is_some() || self.problem.is_some() {
            return None;
        }
        let order = self.pages_taken().ok()?;
        (!order.is_empty() && order.len() <= MAX_EXPAND).then_some(order)
    }
}

#[derive(Clone, Debug)]
struct Snapshot {
    files: Vec<File>,
    selected: BTreeSet<u64>,
    sort: Option<(CombineSortKey, bool)>,
}

#[derive(Default)]
struct State {
    files: Vec<File>,
    selected: BTreeSet<u64>,
    anchor: Option<u64>,
    cursor: Option<u64>,
    sort: Option<(CombineSortKey, bool)>,
    undo: Vec<Snapshot>,
    redo: Vec<Snapshot>,
    range_edit: Option<Snapshot>,
    /// The file whose Pages field has the keyboard.
    editing: Option<u64>,
    next_id: u64,
    revision: u64,
    expanded: BTreeSet<u64>,
    selected_pages: BTreeSet<(u64, usize)>,
    page_anchor: Option<(u64, usize)>,
    conflicts: (Vec<u64>, Vec<bool>, Vec<Vec<(String, String)>>),
}

/// The Combine files list. One per app, owned by the Combine page.
#[derive(uniffi::Object)]
pub struct CombineList {
    state: Mutex<State>,
    renderers: Mutex<HashMap<(u64, u64), PageRenderer>>,
}

impl CombineList {
    fn lock(&self) -> Result<MutexGuard<'_, State>, BridgeError> {
        self.state.lock().map_err(|_| BridgeError::Internal)
    }
}

// MARK: - Pure list helpers (`combine_ui/parts.rs`)

/// File names in the order people expect: case-insensitive, numbers by value.
pub(crate) fn natural(a: &str, b: &str) -> Ordering {
    let (mut a, mut b) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (a.peek().copied(), b.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let take = |it: &mut std::iter::Peekable<std::str::Chars>| {
                    let mut digits = String::new();
                    while let Some(c) = it.peek().copied().filter(char::is_ascii_digit) {
                        digits.push(c);
                        it.next();
                    }
                    digits.trim_start_matches('0').to_owned()
                };
                let (x, y) = (take(&mut a), take(&mut b));
                match x.len().cmp(&y.len()).then_with(|| x.cmp(&y)) {
                    Ordering::Equal => {}
                    other => return other,
                }
            }
            (Some(x), Some(y)) => {
                match x.to_lowercase().cmp(y.to_lowercase()) {
                    Ordering::Equal => {}
                    other => return other,
                }
                a.next();
                b.next();
            }
        }
    }
}

fn combinable(ext: &str) -> bool {
    std::iter::once("pdf").chain(pdfcraft_engine::CONVERTIBLE).any(|c| ext.eq_ignore_ascii_case(c))
}

/// A file's bookmark in the combined PDF: its name without the extension.
/// The name of a merge result: the first file's name with " merged" ("Report merged.pdf").
pub(crate) fn merged_name(first: Option<&str>) -> String {
    match first.map(str::trim).filter(|t| !t.is_empty()) {
        Some(title) => format!("{title} merged.pdf"),
        None => "Merged.pdf".to_owned(),
    }
}

fn title_of(name: &str) -> &str {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && combinable(ext) => stem,
        _ => name,
    }
}

fn combinable_in(dir: &Path, recursive: bool) -> (Vec<std::path::PathBuf>, bool) {
    let mut found = Vec::new();
    let mut more = false;
    let mut folders = vec![(dir.to_path_buf(), 0usize)];
    'walk: while let Some((folder, depth)) = folders.pop() {
        let Ok(entries) = std::fs::read_dir(&folder) else { continue };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else { continue };
            let path = entry.path();
            if kind.is_dir() {
                let hidden = entry.file_name().to_string_lossy().starts_with('.');
                if recursive && !hidden && depth < MAX_FOLDER_DEPTH {
                    folders.push((path, depth + 1));
                }
            } else if path.extension().is_some_and(|e| combinable(&e.to_string_lossy())) && path.is_file() {
                if found.len() >= MAX_FOLDER_FILES {
                    more = true;
                    break 'walk;
                }
                found.push(path);
            }
        }
    }
    found.sort_by(|a, b| natural(&a.to_string_lossy(), &b.to_string_lossy()));
    (found, more)
}

/// Where an arrow key goes from `at` among `n` files, `by` at a time.
fn step_to(at: usize, n: usize, by: usize, down: bool) -> usize {
    let by = by.max(1);
    let last = n.saturating_sub(1);
    let at = at.min(last);
    if down {
        if at >= last / by * by { at } else { at.saturating_add(by).min(last) }
    } else if at < by {
        at
    } else {
        at - by
    }
}

/// The order after moving `moving` to `gap`; `None` when nothing would change.
fn moved_order(ids: &[u64], moving: &BTreeSet<u64>, gap: usize) -> Option<Vec<u64>> {
    let gap = gap.min(ids.len());
    let before = ids.get(..gap).map_or(0, |s| s.iter().filter(|id| moving.contains(id)).count());
    let (taken, mut rest): (Vec<u64>, Vec<u64>) = ids.iter().partition(|id| moving.contains(id));
    if taken.is_empty() {
        return None;
    }
    let at = gap.saturating_sub(before).min(rest.len());
    rest.splice(at..at, taken);
    (rest != ids).then_some(rest)
}

/// A page range (1-based) that takes exactly `pages` from a file of `count` pages; empty when
/// that is all of them in order.
fn range_of(pages: &[usize], count: usize) -> String {
    if pages.len() == count && pages.iter().enumerate().all(|(i, p)| i == *p) {
        return String::new();
    }
    let mut parts: Vec<String> = Vec::new();
    let mut i = 0;
    let step = |a: usize, b: usize| -> i8 {
        if b == a.wrapping_add(1) {
            1
        } else if a == b.wrapping_add(1) {
            -1
        } else {
            0
        }
    };
    while let Some(&start) = pages.get(i) {
        let dir = pages.get(i + 1).map_or(0, |&next| step(start, next));
        let mut end = i;
        while dir != 0 && pages.get(end + 1).is_some_and(|&next| pages.get(end).is_some_and(|&cur| step(cur, next) == dir)) {
            end += 1;
        }
        let last = pages.get(end).copied().unwrap_or(start);
        parts.push(if end == i { format!("{}", start.saturating_add(1)) } else { format!("{}-{}", start.saturating_add(1), last.saturating_add(1)) });
        i = end + 1;
    }
    parts.join(", ")
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Part {
    id: u64,
    group: u64,
    pages: Option<Vec<usize>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Item {
    Page { group: u64, from: u64, nth: usize, page: usize },
    Whole(u64),
}

fn items_of(parts: &[Part]) -> Vec<Item> {
    let mut items = Vec::new();
    for p in parts {
        match &p.pages {
            Some(pages) => items.extend(pages.iter().enumerate().map(|(nth, &page)| Item::Page { group: p.group, from: p.id, nth, page })),
            None => items.push(Item::Whole(p.id)),
        }
    }
    items
}

fn parts_of(items: &[Item], parts: &[Part], new_id: &mut dyn FnMut() -> u64) -> Vec<Part> {
    let mut out: Vec<Part> = Vec::new();
    let mut used: BTreeSet<u64> = BTreeSet::new();
    let mut run: Vec<Item> = Vec::new();
    let mut close = |run: &mut Vec<Item>, out: &mut Vec<Part>, used: &mut BTreeSet<u64>| {
        let Some(Item::Page { group, .. }) = run.first().copied() else { return };
        let id = run.iter().find_map(|i| match i {
            Item::Page { from, .. } if !used.contains(from) => Some(*from),
            _ => None,
        });
        let id = id.unwrap_or_else(&mut *new_id);
        used.insert(id);
        let pages = run.iter().filter_map(|i| if let Item::Page { page, .. } = i { Some(*page) } else { None }).collect();
        out.push(Part { id, group, pages: Some(pages) });
        run.clear();
    };
    for item in items {
        match item {
            Item::Whole(id) => {
                close(&mut run, &mut out, &mut used);
                if let Some(p) = parts.iter().find(|p| p.id == *id) {
                    used.insert(*id);
                    out.push(p.clone());
                }
            }
            Item::Page { group, .. } => {
                if run.first().is_some_and(|f| !matches!(f, Item::Page { group: g, .. } if g == group)) {
                    close(&mut run, &mut out, &mut used);
                }
                run.push(*item);
            }
        }
    }
    close(&mut run, &mut out, &mut used);
    out
}

fn moved_pages(parts: &[Part], moving: &BTreeSet<(u64, usize)>, gap: usize, new_id: &mut dyn FnMut() -> u64) -> Option<Vec<Part>> {
    let items = items_of(parts);
    let gap = gap.min(items.len());
    let picked = |i: &Item| matches!(i, Item::Page { from, nth, .. } if moving.contains(&(*from, *nth)));
    let before = items.get(..gap).map_or(0, |s| s.iter().filter(|i| picked(i)).count());
    let (taken, mut rest): (Vec<Item>, Vec<Item>) = items.iter().partition(|i| picked(i));
    if taken.is_empty() {
        return None;
    }
    let at = gap.saturating_sub(before).min(rest.len());
    rest.splice(at..at, taken);
    let out = parts_of(&rest, parts, new_id);
    (out != parts).then_some(out)
}

fn removed_pages(parts: &[Part], removing: &BTreeSet<(u64, usize)>, new_id: &mut dyn FnMut() -> u64) -> Option<Vec<Part>> {
    let items: Vec<Item> =
        items_of(parts).into_iter().filter(|i| !matches!(i, Item::Page { from, nth, .. } if removing.contains(&(*from, *nth)))).collect();
    let out = parts_of(&items, parts, new_id);
    (out != parts).then_some(out)
}

// MARK: - The list's state changes (`combine_ui/session.rs`, `actions.rs`)

impl State {
    fn snapshot(&self) -> Snapshot {
        Snapshot { files: self.files.clone(), selected: self.selected.clone(), sort: self.sort }
    }

    fn restore(&mut self, s: Snapshot) {
        self.files = s.files;
        self.selected = s.selected;
        self.selected_pages.clear();
        self.page_anchor = None;
        self.sort = s.sort;
        self.range_edit = None;
        self.editing = None;
        self.revision = self.revision.wrapping_add(1);
    }

    fn push_undo(&mut self, before: Snapshot) {
        self.revision = self.revision.wrapping_add(1);
        self.undo.push(before);
        if self.undo.len() > HISTORY {
            self.undo.remove(0);
        }
        self.redo.clear();
    }

    fn record(&mut self) {
        let now = self.snapshot();
        self.push_undo(now);
        self.range_edit = None;
    }

    fn new_id(&mut self) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1);
        id
    }

    fn sort_by(&mut self, key: CombineSortKey, ascending: bool) {
        let mut keyed: Vec<(u8, File)> = self.files.drain(..).map(|f| (f.severity(), f)).collect();
        keyed.sort_by(|(sa, a), (sb, b)| {
            let order = match key {
                CombineSortKey::Name => natural(&a.name, &b.name),
                CombineSortKey::Pages => a.pages.cmp(&b.pages),
                CombineSortKey::Size => a.bytes.len().cmp(&b.bytes.len()),
                CombineSortKey::Modified => match (a.modified, b.modified) {
                    (Some(x), Some(y)) => x.cmp(&y),
                    (x, y) => return x.is_none().cmp(&y.is_none()).then_with(|| natural(&a.name, &b.name)),
                },
                CombineSortKey::Warnings => sa.cmp(sb),
            };
            let order = if ascending { order } else { order.reverse() };
            order.then_with(|| natural(&a.name, &b.name))
        });
        self.files = keyed.into_iter().map(|(_, f)| f).collect();
        self.sort = Some((key, ascending));
    }

    fn parts(&self) -> Vec<Part> {
        self.files
            .iter()
            .map(|f| Part {
                id: f.id,
                group: f.group,
                pages: (f.lock.is_none() && f.problem.is_none()).then(|| f.pages_taken().ok()).flatten().filter(|p| !p.is_empty()),
            })
            .collect()
    }

    fn put_parts(&mut self, parts: Vec<Part>) {
        let old = std::mem::take(&mut self.files);
        let expanded: BTreeSet<u64> = old.iter().filter(|f| self.expanded.contains(&f.id)).map(|f| f.group).collect();
        for p in parts {
            let Some(base) = old.iter().find(|f| f.id == p.id).or_else(|| old.iter().find(|f| f.group == p.group)) else { continue };
            let mut f = base.clone();
            f.id = p.id;
            if let Some(pages) = &p.pages
                && f.pages_taken().ok().as_ref() != Some(pages)
            {
                f.range = range_of(pages, f.pages);
            }
            if expanded.contains(&f.group) {
                self.expanded.insert(f.id);
            }
            self.files.push(f);
        }
        let ids: BTreeSet<u64> = self.files.iter().map(|f| f.id).collect();
        self.selected.retain(|id| ids.contains(id));
    }

    fn set_parts(&mut self, parts: Vec<Part>) {
        self.record();
        self.put_parts(parts);
        self.selected_pages.clear();
        self.page_anchor = None;
        self.sort = None;
    }

    fn join_parts(&mut self) {
        let parts = self.parts();
        let groups: BTreeSet<u64> = parts.iter().map(|p| p.group).collect();
        if groups.len() == parts.len() {
            return;
        }
        let mut next = self.next_id;
        let joined = parts_of(&items_of(&parts), &parts, &mut || {
            let id = next;
            next = next.wrapping_add(1);
            id
        });
        self.next_id = next;
        if joined != parts {
            self.put_parts(joined);
        }
    }

    /// After a list action: one kind of selection at a time, and a file's parts brought side by
    /// side joined.
    fn after(&mut self, page_edit: bool) {
        if !self.selected.is_empty() {
            self.selected_pages.clear();
            self.page_anchor = None;
        }
        if !page_edit {
            self.join_parts();
        }
    }

    fn move_to_gap(&mut self, moving: BTreeSet<u64>, gap: usize) {
        let ids: Vec<u64> = self.files.iter().map(|f| f.id).collect();
        let Some(order) = moved_order(&ids, &moving, gap) else { return };
        self.record();
        let rank: HashMap<u64, usize> = order.iter().enumerate().map(|(i, id)| (*id, i)).collect();
        self.files.sort_by_key(|f| rank.get(&f.id).copied().unwrap_or(usize::MAX));
        self.selected = moving.into_iter().filter(|id| rank.contains_key(id)).collect();
        self.sort = None;
    }

    fn add(&mut self, engine: &Engine, incoming: Vec<(String, Arc<Vec<u8>>, Option<i64>, Option<String>, Option<u64>)>) -> Result<Vec<String>, BridgeError> {
        let mut toasts = Vec::new();
        let mut added = Vec::new();
        for (name, bytes, modified, note, open_doc) in incoming {
            let unreadable = |e: &str| Assessed { pages: 0, sizes: Arc::from(Vec::new()), problem: Some(format!("Can't be read: {e}")), lock: None, notes: Vec::new() };
            let source = bytes.clone();
            let as_pdf = engine.lock()?.as_pdf(&name, &bytes);
            let (bytes, assessed) = match as_pdf {
                Ok(pdf) => {
                    let assessed = assess(&pdf, None);
                    (pdf, assessed)
                }
                Err(e) => {
                    let e = match e {
                        pdfcraft_engine::EditError::Source(m) => m,
                        other => other.to_string(),
                    };
                    let why = e.strip_prefix(&format!("{name}: ")).unwrap_or(&e).to_string();
                    (bytes, Ok(unreadable(&why)))
                }
            };
            let assessed = match assessed {
                Ok(a) => a,
                Err(AssessError::Unreadable(e)) => unreadable(&e),
                Err(AssessError::WrongPassword) => {
                    toasts.push(format!("Couldn't add {name}: the password is wrong"));
                    continue;
                }
            };
            let mut f = File {
                id: 0,
                group: 0,
                name,
                bytes,
                source,
                pages: 0,
                sizes: Arc::from(Vec::new()),
                auth: 0,
                range: String::new(),
                modified,
                problem: None,
                lock: None,
                password: None,
                notes: Vec::new(),
                origin_note: note,
                open_doc,
            };
            f.take(assessed, None);
            added.push(f);
        }
        if !added.is_empty() {
            self.record();
            for mut f in added {
                f.id = self.new_id();
                f.group = f.id;
                self.files.push(f);
            }
            if let Some((key, ascending)) = self.sort {
                self.sort_by(key, ascending);
            }
        }
        Ok(toasts)
    }

    fn duplicate_warnings(&self) -> Vec<bool> {
        let files = &self.files;
        let mut candidates: HashMap<(&str, usize), Vec<usize>> = HashMap::new();
        for (i, f) in files.iter().enumerate() {
            candidates.entry((&f.name, f.source.len())).or_default().push(i);
        }
        let mut twice = vec![false; files.len()];
        for indices in candidates.values() {
            let Some(first) = indices.first().and_then(|i| files.get(*i)) else { continue };
            if indices.iter().all(|i| files.get(*i).is_some_and(|f| f.group == first.group)) {
                continue;
            }
            let mut contents: HashMap<&[u8], Vec<usize>> = HashMap::new();
            for &i in indices {
                if let Some(f) = files.get(i) {
                    contents.entry(f.source.as_slice()).or_default().push(i);
                }
            }
            for copies in contents.values() {
                let Some(first) = copies.first().and_then(|i| files.get(*i)) else { continue };
                if copies.iter().any(|i| files.get(*i).is_some_and(|f| f.group != first.group)) {
                    for &i in copies {
                        if let Some(flag) = twice.get_mut(i) {
                            *flag = true;
                        }
                    }
                }
            }
        }
        twice
    }

    fn refresh_conflicts(&mut self, engine: &Engine) -> Result<(), BridgeError> {
        let ids: Vec<u64> = self.files.iter().map(|f| f.id).collect();
        let locks: Vec<bool> = self.files.iter().map(|f| f.password.is_some()).collect();
        if self.conflicts.0 == ids && self.conflicts.1 == locks && self.conflicts.2.len() == ids.len() {
            return Ok(());
        }
        let mut groups: Vec<u64> = Vec::new();
        let mut sources: Vec<pdfcraft_engine::CombineSource> = Vec::new();
        let mut passwords: Vec<Option<&str>> = Vec::new();
        for f in &self.files {
            if groups.contains(&f.group) {
                continue;
            }
            groups.push(f.group);
            sources.push((f.name.clone(), f.bytes.clone(), None));
            passwords.push(f.password.as_deref());
        }
        let per_group = engine.lock()?.combine_field_conflicts(&sources, &passwords);
        let per_file =
            self.files.iter().map(|f| groups.iter().position(|g| *g == f.group).and_then(|at| per_group.get(at)).cloned().unwrap_or_default()).collect();
        self.conflicts = (ids, locks, per_file);
        Ok(())
    }

    fn blocker(&self) -> Option<String> {
        if self.files.iter().filter(|f| !f.unreadable()).map(|f| f.group).collect::<BTreeSet<u64>>().len() < 2 {
            return Some(match self.files.iter().find(|f| f.unreadable()) {
                Some(f) => format!("{} can't be combined: {}", f.name, f.problem.as_deref().unwrap_or_default()),
                None => "Add at least two files".to_string(),
            });
        }
        for f in &self.files {
            if f.unreadable() {
                continue;
            }
            if let Some(p) = &f.problem {
                return Some(format!("{} can't be combined: {p}", f.name));
            }
            if let Err(e) = f.selection() {
                return Some(format!("Check the pages of {}: {e}", f.name));
            }
        }
        None
    }
}

fn field_warning(renames: &[(String, String)]) -> String {
    let shown: Vec<String> = renames.iter().take(3).map(|(old, new)| format!("{old} → {new}")).collect();
    let list = shown.join(", ");
    if renames.len() == 1 {
        format!("1 field name collides with earlier files and will be renamed: {list}")
    } else {
        format!("{} field names collide with earlier files and will be renamed: {list}", renames.len())
    }
}

fn read_named(path: &str) -> Result<(String, Vec<u8>, Option<i64>), String> {
    let p = Path::new(path);
    let name = p.file_name().map_or_else(|| path.to_string(), |n| n.to_string_lossy().into_owned());
    let bytes = std::fs::read(p).map_err(|e| format!("Couldn't read {name}: {e}"))?;
    let modified = std::fs::metadata(p).and_then(|m| m.modified()).ok().and_then(unix_seconds);
    Ok((name, bytes, modified))
}

fn to_u32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

#[uniffi::export]
impl Engine {
    /// A new, empty Combine files list.
    pub fn new_combine_list(&self) -> Arc<CombineList> {
        CombineList::new()
    }
}

#[uniffi::export]
impl CombineList {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self { state: Mutex::new(State::default()), renderers: Mutex::new(HashMap::new()) })
    }

    /// Everything the page shows. Opens the files once per change of the list to preview the
    /// form field renames combining would make.
    pub fn state(&self, engine: Arc<Engine>) -> Result<CombineState, BridgeError> {
        let mut s = self.lock()?;
        s.refresh_conflicts(&engine)?;
        let ids: Vec<u64> = s.files.iter().map(|f| f.id).collect();
        s.selected.retain(|id| ids.contains(id));
        // A file stays expanded only while it can show as its pages.
        let keep: BTreeSet<u64> = s.files.iter().filter(|f| s.expanded.contains(&f.id) && f.pages_shown().is_some()).map(|f| f.id).collect();
        s.expanded = keep;
        // Pages stay picked only while they show.
        let shown: BTreeSet<(u64, usize)> =
            s.files.iter().filter(|f| s.expanded.contains(&f.id)).flat_map(|f| (0..f.selection().map_or(0, |(k, _)| k)).map(move |n| (f.id, n))).collect();
        s.selected_pages.retain(|p| shown.contains(p));
        if s.selected_pages.is_empty() {
            s.page_anchor = None;
        }
        let twice = s.duplicate_warnings();
        let mut rows = Vec::with_capacity(s.files.len());
        for (i, f) in s.files.iter().enumerate() {
            let check = f.selection();
            let mut errors: Vec<String> = f.problem.iter().cloned().collect();
            if let Err(e) = &check {
                errors.push(e.clone());
            }
            let dup = twice.get(i).copied().unwrap_or(false);
            let mut warnings = f.notes.clone();
            if dup {
                warnings.push("Added more than once".to_string());
            }
            if let Some(renames) = s.conflicts.2.get(i).filter(|r| !r.is_empty()) {
                warnings.push(field_warning(renames));
            }
            let expanded = s.expanded.contains(&f.id);
            rows.push(CombineRow {
                id: f.id,
                group: f.group,
                name: f.name.clone(),
                pages: to_u32(f.pages),
                range: f.range.clone(),
                taken: check.as_ref().ok().map(|(k, _)| to_u32(*k)),
                range_error: check.as_ref().err().cloned(),
                first_page: check.as_ref().ok().map(|(_, first)| to_u32(*first)),
                size: f.bytes.len() as u64,
                modified: f.modified,
                problem: f.problem.clone(),
                lock: f.lock,
                errors,
                warnings,
                notes: f.notes.clone(),
                twice: dup,
                selected: s.selected.contains(&f.id),
                unreadable: f.unreadable(),
                expandable: f.expandable(),
                expanded,
                previewable: f.lock.is_none() && f.problem.is_none() && !f.sizes.is_empty(),
                page_sizes: f.sizes.iter().map(|(w, h)| PageSizePt { width: *w, height: *h }).collect(),
                pages_taken: f.pages_taken().unwrap_or_default().into_iter().map(to_u32).collect(),
            });
        }
        // The grid's places, and the gaps a drop before each means.
        let n = s.files.len();
        let mut cells: Vec<GridCell> = Vec::new();
        let mut page_total_items = 0usize;
        for (file, f) in s.files.iter().enumerate() {
            let shown = if s.expanded.contains(&f.id) { f.pages_shown() } else { None };
            let count = if f.lock.is_none() && f.problem.is_none() { f.selection().ok().map(|(k, _)| k).filter(|k| *k > 0).unwrap_or(1) } else { 1 };
            match shown {
                Some(order) => {
                    let of = order.len();
                    for (nth, page) in order.iter().enumerate() {
                        // A drop inside an expanded file's pages goes to the nearer end of it.
                        let file_gap = if nth == 0 || nth.saturating_mul(2) < of { file } else { file + 1 };
                        cells.push(GridCell {
                            file_index: to_u32(file),
                            file_id: f.id,
                            page: Some(GridPage { nth: to_u32(nth), page: to_u32(*page), of: to_u32(of) }),
                            selected: s.selected.contains(&f.id) || s.selected_pages.contains(&(f.id, nth)),
                            file_gap: to_u32(file_gap),
                            page_gap: to_u32(page_total_items),
                        });
                        page_total_items += 1;
                    }
                }
                None => {
                    cells.push(GridCell {
                        file_index: to_u32(file),
                        file_id: f.id,
                        page: None,
                        selected: s.selected.contains(&f.id),
                        file_gap: to_u32(file),
                        page_gap: to_u32(page_total_items),
                    });
                    page_total_items += count;
                }
            }
        }
        let selected: Vec<bool> = s.files.iter().map(|f| s.selected.contains(&f.id)).collect();
        let can_up = selected.iter().skip_while(|x| **x).any(|x| *x);
        let can_down = selected.iter().rev().skip_while(|x| **x).any(|x| *x);
        let mut counted = BTreeSet::new();
        let size_total: u64 = s.files.iter().filter(|f| counted.insert(f.group)).map(|f| f.bytes.len() as u64).sum();
        let page_total: u64 = s.files.iter().filter_map(|f| f.selection().ok()).map(|(k, _)| k as u64).sum();
        let file_count = to_u32(s.files.iter().map(|f| f.group).collect::<BTreeSet<u64>>().len());
        let attention = to_u32(s.files.iter().filter(|f| f.problem.is_some() || f.selection().is_err()).map(|f| f.group).collect::<BTreeSet<u64>>().len());
        Ok(CombineState {
            rows,
            cells,
            end_file_gap: to_u32(n),
            end_page_gap: to_u32(page_total_items),
            selected_count: to_u32(s.selected.len()),
            selected_pages_count: to_u32(s.selected_pages.len()),
            sort_key: s.sort.map(|(k, _)| k),
            sort_ascending: s.sort.is_none_or(|(_, a)| a),
            can_undo: !s.undo.is_empty(),
            can_redo: !s.redo.is_empty(),
            can_move_up: can_up,
            can_move_down: can_down,
            locked_selected: s.files.iter().any(|f| f.lock.is_some() && s.selected.contains(&f.id)),
            can_expand_all: s.files.iter().any(|f| !s.expanded.contains(&f.id) && f.expandable()),
            can_collapse_all: !s.expanded.is_empty(),
            blocker: s.blocker(),
            file_count,
            page_total,
            size_total,
            attention,
            revision: s.revision,
            cursor: s.cursor,
        })
    }

    pub fn is_empty(&self) -> Result<bool, BridgeError> {
        Ok(self.lock()?.files.is_empty())
    }

    /// Add files picked or dropped (paths), as one undo step. Returns messages to show.
    pub fn add_paths(&self, engine: Arc<Engine>, paths: Vec<String>) -> Result<Vec<String>, BridgeError> {
        let mut toasts = Vec::new();
        let mut incoming = Vec::new();
        for p in &paths {
            match read_named(p) {
                Ok((name, bytes, modified)) => incoming.push((name, Arc::new(bytes), modified, None, None)),
                Err(e) => toasts.push(e),
            }
        }
        let mut s = self.lock()?;
        toasts.extend(s.add(&engine, incoming)?);
        s.after(false);
        Ok(toasts)
    }

    /// Add files by bytes (tests and drops without a path).
    pub fn add_files(&self, engine: Arc<Engine>, files: Vec<CombineIncoming>) -> Result<Vec<String>, BridgeError> {
        let incoming = files.into_iter().map(|f| (f.name, Arc::new(f.bytes), f.modified, None, None)).collect();
        let mut s = self.lock()?;
        let toasts = s.add(&engine, incoming)?;
        s.after(false);
        Ok(toasts)
    }

    /// Add the PDFs, images and text files in `folder` (and its subfolders, if `recursive`).
    pub fn add_folder(&self, engine: Arc<Engine>, folder: String, recursive: bool) -> Result<Vec<String>, BridgeError> {
        let dir = Path::new(&folder);
        let (paths, more) = combinable_in(dir, recursive);
        let name = dir.file_name().map_or_else(|| folder.clone(), |n| n.to_string_lossy().into_owned());
        if paths.is_empty() {
            return Ok(vec![format!("No PDFs, images or text files found in {name}")]);
        }
        let mut toasts = self.add_paths(engine, paths.iter().map(|p| p.to_string_lossy().into_owned()).collect())?;
        if more {
            toasts.push(format!("Added the first {MAX_FOLDER_FILES} files in {name}"));
        }
        Ok(toasts)
    }

    /// Add documents open in tabs, as they are now; those already in the list stay out.
    pub fn add_open_documents(&self, engine: Arc<Engine>, documents: Vec<u64>) -> Result<Vec<String>, BridgeError> {
        let mut incoming = Vec::new();
        {
            let s = self.lock()?;
            let session = engine.lock()?;
            for id in documents {
                let Some(d) = session.get(doc(id)) else { continue };
                if s.files.iter().any(|f| f.open_doc == Some(id)) {
                    continue;
                }
                let modified =
                    if d.dirty { None } else { d.path.as_ref().and_then(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok()).and_then(unix_seconds) };
                let note = d.dirty.then(|| "Includes unsaved changes".to_string());
                let name = if d.name.to_ascii_lowercase().ends_with(".pdf") { d.name.clone() } else { format!("{}.pdf", d.name) };
                incoming.push((name, d.bytes.clone(), modified, note, Some(id)));
            }
        }
        let mut s = self.lock()?;
        let toasts = s.add(&engine, incoming)?;
        s.after(false);
        Ok(toasts)
    }

    /// The open documents already in the list.
    pub fn open_documents_in_list(&self) -> Result<Vec<u64>, BridgeError> {
        Ok(self.lock()?.files.iter().filter_map(|f| f.open_doc).collect())
    }

    /// Select exactly these files (the table's own selection).
    pub fn set_selection(&self, ids: Vec<u64>) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.selected_pages.clear();
        s.page_anchor = None;
        let last = ids.last().copied();
        s.selected = ids.into_iter().collect();
        if last.is_some() {
            (s.anchor, s.cursor) = (last, last);
        }
        Ok(())
    }

    /// A click on file `index` (⌘ toggles it, Shift selects up to it).
    pub fn click(&self, index: u32, shift: bool, command: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.selected_pages.clear();
        let ids: Vec<u64> = s.files.iter().map(|f| f.id).collect();
        let i = index as usize;
        let Some(&id) = ids.get(i) else { return Ok(()) };
        if shift {
            let from = s.anchor.and_then(|a| ids.iter().position(|x| *x == a)).unwrap_or(i);
            let range: Vec<u64> = ids.get(from.min(i)..=from.max(i)).unwrap_or_default().to_vec();
            if !command {
                s.selected.clear();
            }
            s.selected.extend(range);
            s.cursor = Some(id);
        } else if command {
            if !s.selected.remove(&id) {
                s.selected.insert(id);
            }
            (s.anchor, s.cursor) = (Some(id), Some(id));
        } else {
            s.selected = BTreeSet::from([id]);
            (s.anchor, s.cursor) = (Some(id), Some(id));
        }
        s.after(false);
        Ok(())
    }

    pub fn select_all(&self) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.selected_pages.clear();
        s.selected = s.files.iter().map(|f| f.id).collect();
        Ok(())
    }

    /// An arrow key: `by` files on (a grid row's length for Up/Down in the grid).
    pub fn step(&self, down: bool, by: u32, extend: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.selected_pages.clear();
        let ids: Vec<u64> = s.files.iter().map(|f| f.id).collect();
        let n = ids.len();
        let index_of = |id: Option<u64>| id.and_then(|id| ids.iter().position(|x| *x == id));
        let next = match index_of(s.cursor) {
            Some(c) => step_to(c, n, by as usize, down),
            None if down => 0,
            None => n.saturating_sub(1),
        };
        let Some(&id) = ids.get(next) else { return Ok(()) };
        if extend {
            let from = index_of(s.anchor).unwrap_or(next);
            s.selected = ids.get(from.min(next)..=from.max(next)).unwrap_or_default().iter().copied().collect();
        } else {
            s.selected = BTreeSet::from([id]);
            s.anchor = Some(id);
        }
        s.cursor = Some(id);
        Ok(())
    }

    /// Move the selected files one place up or down; blocks move together.
    pub fn move_selection(&self, up: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        let selected: Vec<bool> = s.files.iter().map(|f| s.selected.contains(&f.id)).collect();
        let movable = if up { selected.iter().skip_while(|x| **x).any(|x| *x) } else { selected.iter().rev().skip_while(|x| **x).any(|x| *x) };
        if !movable {
            return Ok(());
        }
        s.record();
        let sel = s.selected.clone();
        let list = &mut s.files;
        if up {
            for i in 1..list.len() {
                if sel.contains(&list[i].id) && !sel.contains(&list[i - 1].id) {
                    list.swap(i, i - 1);
                }
            }
        } else {
            for i in (0..list.len().saturating_sub(1)).rev() {
                if sel.contains(&list[i].id) && !sel.contains(&list[i + 1].id) {
                    list.swap(i, i + 1);
                }
            }
        }
        s.sort = None;
        s.after(false);
        Ok(())
    }

    /// The trash and Delete: the selected pages while there are any, else the selected files.
    pub fn remove_selected(&self) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        if s.selected.is_empty() && !s.selected_pages.is_empty() {
            let removing = s.selected_pages.clone();
            Self::remove_pages_in(&mut s, removing);
            return Ok(());
        }
        let ids: Vec<u64> = s.files.iter().map(|f| f.id).collect();
        let Some(first) = ids.iter().position(|id| s.selected.contains(id)) else { return Ok(()) };
        s.record();
        let sel = std::mem::take(&mut s.selected);
        s.files.retain(|f| !sel.contains(&f.id));
        let next = s.files.get(first).or(s.files.last()).map(|f| f.id);
        s.selected = next.into_iter().collect();
        (s.anchor, s.cursor) = (next, next);
        s.after(false);
        Ok(())
    }

    /// One file's card trash: that file only.
    pub fn remove_file(&self, id: u64) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        if !s.files.iter().any(|f| f.id == id) {
            return Ok(());
        }
        s.record();
        s.files.retain(|f| f.id != id);
        s.selected.remove(&id);
        if s.anchor == Some(id) {
            s.anchor = None;
        }
        if s.cursor == Some(id) {
            s.cursor = None;
        }
        s.after(false);
        Ok(())
    }

    /// A file (and the rest of the selection, if it is selected) dropped at file gap `gap`, if
    /// the list hasn't changed since the drag began.
    pub fn drop_at(&self, file: u64, revision: u64, gap: u32) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        if revision != s.revision || !s.files.iter().any(|f| f.id == file) {
            return Ok(());
        }
        let moving = if s.selected.contains(&file) { s.selected.clone() } else { BTreeSet::from([file]) };
        s.move_to_gap(moving, gap as usize);
        s.after(false);
        Ok(())
    }

    /// Sort by a column, as one undo step.
    pub fn sort(&self, key: CombineSortKey, ascending: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.record();
        s.sort_by(key, ascending);
        s.after(false);
        Ok(())
    }

    /// File `id`'s Pages field took the keyboard: its first change makes the undo step, and the
    /// rest of the typing belongs to it.
    pub fn begin_range_edit(&self, id: u64) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.range_edit = Some(s.snapshot());
        s.editing = Some(id);
        Ok(())
    }

    /// The Pages field let go of the keyboard.
    pub fn end_range_edit(&self) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.range_edit = None;
        s.editing = None;
        Ok(())
    }

    pub fn set_range(&self, id: u64, range: String) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        let Some(at) = s.files.iter().position(|f| f.id == id) else { return Ok(()) };
        if s.files.get(at).is_some_and(|f| f.range == range) {
            return Ok(());
        }
        match s.range_edit.take() {
            Some(before) => s.push_undo(before),
            None if s.editing == Some(id) => s.revision = s.revision.wrapping_add(1),
            None => s.record(),
        }
        if let Some(f) = s.files.get_mut(at) {
            f.range = range;
        }
        Ok(())
    }

    pub fn undo(&self) -> Result<(), BridgeError> {
        self.history_step(true)
    }

    pub fn redo(&self) -> Result<(), BridgeError> {
        self.history_step(false)
    }

    /// The files Unlock… asks a password for: row `id` (and the rest of the selection, if it is
    /// selected), or the locked selected files when `id` is absent.
    pub fn unlock_targets(&self, id: Option<u64>) -> Result<Vec<u64>, BridgeError> {
        let mut s = self.lock()?;
        let locked: BTreeSet<u64> = s.files.iter().filter(|f| f.lock.is_some()).map(|f| f.id).collect();
        let ids: Vec<u64> = s.files.iter().map(|f| f.id).collect();
        Ok(match id {
            Some(id) if s.selected.contains(&id) => ids.into_iter().filter(|x| s.selected.contains(x) && locked.contains(x)).collect(),
            Some(id) => {
                s.selected = BTreeSet::from([id]);
                (s.anchor, s.cursor) = (Some(id), Some(id));
                vec![id]
            }
            None => ids.into_iter().filter(|x| s.selected.contains(x) && locked.contains(x)).collect(),
        })
    }

    /// Try `password` on the protected files `ids`, as one undo step. Returns `None` when it
    /// opened none of them (Wrong password), else a message to show (possibly empty).
    pub fn unlock(&self, ids: Vec<u64>, password: String) -> Result<Option<String>, BridgeError> {
        let mut s = self.lock()?;
        let groups: BTreeSet<u64> = ids.iter().filter_map(|id| s.files.iter().find(|f| f.id == *id && f.lock.is_some())).map(|f| f.group).collect();
        let mut accepted = Vec::new();
        for group in &groups {
            let Some(f) = s.files.iter().find(|f| f.group == *group) else { continue };
            if let Ok(a) = assess(&f.bytes, Some(&password)) {
                accepted.push((*group, a));
            }
        }
        if accepted.is_empty() {
            return Ok(None);
        }
        s.record();
        let tried = groups.len();
        let mut unlocked = 0;
        for (group, a) in accepted {
            let mut auth = None;
            for f in s.files.iter_mut().filter(|f| f.group == group) {
                f.take(a.clone(), Some(password.clone()));
                f.auth = *auth.get_or_insert(f.auth);
            }
            unlocked += usize::from(s.files.iter().any(|f| f.group == group && f.lock.is_none()));
        }
        Ok(Some(if tried > 1 { format!("Unlocked {unlocked} of {tried} files") } else { String::new() }))
    }

    /// Show one file as its pages in the grid, or as its card again (a view, no undo step).
    pub fn expand(&self, id: u64, on: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        if on {
            if s.files.iter().any(|f| f.id == id && f.expandable()) {
                s.expanded.insert(id);
            }
        } else {
            s.expanded.remove(&id);
            s.cursor = Some(id);
        }
        Ok(())
    }

    pub fn expand_all(&self, on: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        s.expanded = if on { s.files.iter().filter(|f| f.expandable()).map(|f| f.id).collect() } else { BTreeSet::new() };
        Ok(())
    }

    /// A page card clicked (⌘ toggles it, Shift selects every page from the last one clicked).
    pub fn click_page(&self, id: u64, nth: u32, shift: bool, command: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        let page = (id, nth as usize);
        s.selected.clear();
        s.cursor = Some(id);
        if shift && let Some(from) = s.page_anchor {
            let order: Vec<(u64, usize)> = s
                .files
                .iter()
                .filter(|f| s.expanded.contains(&f.id))
                .flat_map(|f| (0..f.pages_taken().map_or(0, |p| p.len())).map(move |n| (f.id, n)))
                .collect();
            let (a, b) = (order.iter().position(|p| *p == from), order.iter().position(|p| *p == page));
            if let (Some(a), Some(b)) = (a, b) {
                if !command {
                    s.selected_pages.clear();
                }
                let range: Vec<(u64, usize)> = order.get(a.min(b)..=a.max(b)).unwrap_or_default().to_vec();
                s.selected_pages.extend(range);
                return Ok(());
            }
        }
        if command {
            if !s.selected_pages.remove(&page) {
                s.selected_pages.insert(page);
            }
        } else {
            s.selected_pages = BTreeSet::from([page]);
        }
        s.page_anchor = Some(page);
        Ok(())
    }

    /// A page card (and the rest of the selected pages, if it is selected) dropped before page
    /// `gap` of the list, if the list hasn't changed since the drag began.
    pub fn move_pages(&self, id: u64, nth: u32, revision: u64, gap: u32) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        if revision != s.revision {
            return Ok(());
        }
        let page = (id, nth as usize);
        let moving = if s.selected_pages.contains(&page) { s.selected_pages.clone() } else { BTreeSet::from([page]) };
        let parts = s.parts();
        let mut next = s.next_id;
        let moved = moved_pages(&parts, &moving, gap as usize, &mut || {
            let id = next;
            next = next.wrapping_add(1);
            id
        });
        s.next_id = next;
        if let Some(moved) = moved {
            s.set_parts(moved);
        }
        s.after(true);
        Ok(())
    }

    /// One page's trash.
    pub fn remove_page(&self, id: u64, nth: u32) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        Self::remove_pages_in(&mut s, BTreeSet::from([(id, nth as usize)]));
        Ok(())
    }

    /// The files Combine would leave out (they can't be read), each file once.
    pub fn unreadable_files(&self) -> Result<Vec<LeftOutFile>, BridgeError> {
        let s = self.lock()?;
        let mut seen = BTreeSet::new();
        Ok(s.files
            .iter()
            .filter(|f| f.unreadable() && seen.insert(f.group))
            .map(|f| LeftOutFile { name: f.name.clone(), why: f.problem.clone().unwrap_or_default() })
            .collect())
    }

    /// Combine the listed files (leaving out those that can't be read) into a new, unsaved
    /// document named after the first file ("Report merged.pdf"). The list is cleared on success
    /// and kept on failure.
    pub fn combine(&self, engine: Arc<Engine>) -> Result<CombineResult, BridgeError> {
        let bytes = {
            let s = self.lock()?;
            let files: Vec<&File> = s.files.iter().filter(|f| !f.unreadable()).collect();
            if files.is_empty() {
                return Err(BridgeError::Edit { message: "Add at least two files".into() });
            }
            let count = files.iter().map(|f| f.group).collect::<BTreeSet<u64>>().len();
            let groups: Vec<u64> = files.iter().map(|f| f.group).collect();
            let sources: Vec<pdfcraft_engine::CombineSource> =
                files.iter().map(|f| (title_of(&f.name).to_string(), f.bytes.clone(), Some(f.range.clone()).filter(|r| !r.trim().is_empty()))).collect();
            let passwords: Vec<Option<&str>> = files.iter().map(|f| f.password.as_deref()).collect();
            let bytes = engine
                .lock()?
                .combine_grouped(&sources, &groups, &passwords)
                .map_err(|e| BridgeError::Edit { message: format!("Couldn't merge files: {e}") })?;
            let name = merged_name(sources.first().map(|s| s.0.as_str()));
            (bytes, count, name)
        };
        let document = engine.open_created(&bytes.2, bytes.0)?;
        self.clear()?;
        Ok(CombineResult { document, files: to_u32(bytes.1) })
    }

    /// Forget the list (the Combine files tab closed).
    pub fn clear(&self) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        let revision = s.revision.wrapping_add(1);
        *s = State { revision, ..State::default() };
        if let Ok(mut r) = self.renderers.lock() {
            r.clear();
        }
        Ok(())
    }

    /// A thumbnail of `page` (0-based) of file `id`, its longest side `max_side` pixels. Renders
    /// on the calling thread (call it off the main thread). `None` when the file is gone or its
    /// page size is unknown.
    pub fn thumbnail(&self, id: u64, page: u32, max_side: u32) -> Result<Option<RenderedImage>, BridgeError> {
        let (key, bytes, password, size) = {
            let s = self.lock()?;
            let Some(f) = s.files.iter().find(|f| f.id == id) else { return Ok(None) };
            let Some(size) = f.sizes.get(page as usize).copied() else { return Ok(None) };
            ((f.group, f.auth), f.bytes.clone(), f.password.clone(), size)
        };
        let longest = size.0.max(size.1);
        if !(longest.is_finite() && longest > 0.0) {
            return Ok(None);
        }
        let scale = (max_side as f32).min(MAX_THUMB_SIDE) / longest;
        let taken = self.renderers.lock().ok().and_then(|mut r| r.remove(&key));
        let mut renderer = taken.unwrap_or_else(|| {
            let config = RenderConfig { password: password.as_deref().map(Arc::from), ..Default::default() }.on_screen();
            PageRenderer::new(bytes, config)
        });
        let r = renderer.render(RenderRequest { page: page as usize, scale, tag: u64::from(page), ..Default::default() });
        if let Ok(mut cache) = self.renderers.lock() {
            // Keep a few parsed files: those shown together.
            if cache.len() >= 8
                && let Some(k) = cache.keys().next().copied()
            {
                cache.remove(&k);
            }
            cache.insert(key, renderer);
        }
        // `Pixels` reads as the raster's bytes (R, G, B, A in memory): one copy of them.
        let rgba = r.rgba.to_vec();
        Ok(Some(RenderedImage {
            page,
            tag: u64::from(page),
            scale,
            tile_x: None,
            tile_y: None,
            width: r.width,
            height: r.height,
            rgba,
            error: r.error,
        }))
    }
}

impl CombineList {
    fn history_step(&self, undo: bool) -> Result<(), BridgeError> {
        let mut s = self.lock()?;
        let state = if undo { s.undo.pop() } else { s.redo.pop() };
        let Some(state) = state else { return Ok(()) };
        let now = s.snapshot();
        if undo {
            s.redo.push(now);
        } else {
            s.undo.push(now);
        }
        s.restore(state);
        Ok(())
    }

    fn remove_pages_in(s: &mut State, removing: BTreeSet<(u64, usize)>) {
        if removing.is_empty() {
            return;
        }
        let parts = s.parts();
        let mut next = s.next_id;
        let left = removed_pages(&parts, &removing, &mut || {
            let id = next;
            next = next.wrapping_add(1);
            id
        });
        s.next_id = next;
        if let Some(left) = left {
            s.set_parts(left);
        }
        s.after(true);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn natural_order_counts_numbers() {
        let mut v = vec!["scan10.pdf", "Scan2.pdf", "scan1.pdf"];
        v.sort_by(|a, b| natural(a, b));
        assert_eq!(v, ["scan1.pdf", "Scan2.pdf", "scan10.pdf"]);
    }

    #[test]
    fn ranges_rewrite_runs() {
        assert_eq!(range_of(&[0, 1, 2], 3), "");
        assert_eq!(range_of(&[0, 1, 2, 5], 8), "1-3, 6");
        assert_eq!(range_of(&[4, 3, 2], 8), "5-3");
    }

    #[test]
    fn moving_files_to_gaps() {
        let ids = [1, 2, 3, 4];
        assert_eq!(moved_order(&ids, &BTreeSet::from([1]), 3), Some(vec![2, 3, 1, 4]));
        assert_eq!(moved_order(&ids, &BTreeSet::from([4]), 0), Some(vec![4, 1, 2, 3]));
        assert_eq!(moved_order(&ids, &BTreeSet::from([2]), 2), None);
    }

    #[test]
    fn a_page_moved_into_another_file_splits_it() {
        let parts = vec![Part { id: 1, group: 1, pages: Some(vec![0, 1, 2]) }, Part { id: 2, group: 2, pages: Some(vec![0, 1]) }];
        let mut next = 10;
        let mut new_id = || {
            next += 1;
            next
        };
        // Page 1 of file 2 (nth 1) moved between pages 1 and 2 of file 1 (gap 1).
        let moved = moved_pages(&parts, &BTreeSet::from([(2, 1)]), 1, &mut new_id).unwrap_or_default();
        let pages: Vec<(u64, Vec<usize>)> = moved.iter().map(|p| (p.group, p.pages.clone().unwrap_or_default())).collect();
        assert_eq!(pages, vec![(1, vec![0]), (2, vec![1]), (1, vec![1, 2]), (2, vec![0])]);
        // Removing the moved page joins file 1's parts again.
        let removed = removed_pages(&moved, &BTreeSet::from([(moved[1].id, 0)]), &mut new_id).unwrap_or_default();
        let pages: Vec<(u64, Vec<usize>)> = removed.iter().map(|p| (p.group, p.pages.clone().unwrap_or_default())).collect();
        assert_eq!(pages, vec![(1, vec![0, 1, 2]), (2, vec![0])]);
    }

    #[test]
    fn steps_stay_in_bounds() {
        assert_eq!(step_to(0, 5, 1, false), 0);
        assert_eq!(step_to(4, 5, 1, true), 4);
        assert_eq!(step_to(1, 7, 3, true), 4);
        assert_eq!(step_to(4, 7, 3, true), 6);
    }
}
