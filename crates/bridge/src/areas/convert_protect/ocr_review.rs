//! Correct recognized text (upstream `workflows/ocr_verify.rs`): a finished recognition kept
//! for review before it is applied. Words are corrected, removed and restored, vouched for one
//! by one or a page at a time, added to a per-language user dictionary, walked by their
//! uncertainty, re-read by page or by a drawn region, and applied a page at a time or all at
//! once. Every review change can be undone within the review (they are not document edits).
//! The review lives here, beside the engine, so the rules are the upstream app's own.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use pdfcraft_engine::DocId;
use pdfcraft_engine::ocr::{OcrGuard, OcrPage, OcrSettings, PlacedWord, clamp_region};

use super::{JobResult, OcrOutcome, edit_err, io, take_result, u32_of, usize_of};
use crate::{BridgeError, DocumentSummary, Engine};
#[cfg(any(test, debug_assertions))]
use crate::doc;

/// One review change, so it can be undone (upstream `Op`).
#[derive(Clone, Debug)]
enum Op {
    Corrected { key: (usize, usize), before: String },
    Removed { key: (usize, usize) },
    Restored { key: (usize, usize) },
    WordVerified { key: (usize, usize), on: bool },
    Dictionary { word: String },
    /// A re-read (a region or the whole page) replaced the page's words.
    Region { page: usize, before: Vec<PlacedWord>, keys: PageKeys },
    PageVerified { page: usize, on: bool },
    /// "Reject entire page": the page's words were cleared.
    PageCleared { page: usize, before: Vec<PlacedWord>, keys: PageKeys },
}

/// One page's positional review marks, saved when its word list is replaced.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct PageKeys {
    removed: Vec<usize>,
    verified: Vec<usize>,
}

#[derive(Default)]
struct RereadProgress {
    cancel: bool,
    result: Option<Result<Vec<PlacedWord>, String>>,
}

struct Reread {
    page: usize,
    /// View-space points on the page, for a region re-read.
    region: Option<[f32; 4]>,
    progress: Arc<Mutex<RereadProgress>>,
}

/// A recognition under review. Word keys are (document page, word index).
struct Review {
    doc: DocId,
    guard: OcrGuard,
    editable: bool,
    /// The run's settings; a re-read reads with them (in the captured language).
    settings: OcrSettings,
    pages: Vec<OcrPage>,
    removed: BTreeSet<(usize, usize)>,
    verified: BTreeSet<(usize, usize)>,
    verified_pages: BTreeSet<usize>,
    dictionary: BTreeSet<String>,
    /// Pages already applied with "Accept entire page": never written twice.
    applied_pages: BTreeSet<usize>,
    history: Vec<Op>,
    dictionary_dir: Option<PathBuf>,
    language: String,
    message: String,
    failed: bool,
    reread: Option<Reread>,
}

fn reviews() -> &'static Mutex<HashMap<u64, Review>> {
    static REVIEWS: OnceLock<Mutex<HashMap<u64, Review>>> = OnceLock::new();
    REVIEWS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn dictionary_path(dir: &Path, language: &str) -> Result<PathBuf, String> {
    if language.is_empty() || language.len() > 32 || !language.bytes().all(|b| b.is_ascii_alphabetic() || b == b'-') {
        return Err("invalid OCR dictionary language".into());
    }
    Ok(dir.join(format!("ocr-dictionary-{language}.txt")))
}

fn read_dictionary(path: &Path) -> Result<String, String> {
    use std::io::Read as _;
    let mut text = String::new();
    match std::fs::File::open(path) {
        Ok(file) => {
            file.take((pdfcraft_engine::ocr::dictionary::MAX_BYTES + 1) as u64).read_to_string(&mut text).map_err(|e| e.to_string())?;
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.to_string()),
    }
    Ok(text)
}

/// Write `bytes` to `path` through a temporary file beside it, so a failed write never leaves
/// half a dictionary.
fn write_atomically(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let tmp = path.with_extension("txt.tmp");
    std::fs::write(&tmp, bytes).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        e.to_string()
    })
}

/// Levenshtein distance between `a` and `b`, given up once it is sure to exceed `max`.
fn edit_distance_within(a: &str, b: &str, max: usize) -> Option<usize> {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    if a.len().abs_diff(b.len()) > max {
        return None;
    }
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut cur = vec![0usize; b.len() + 1];
    for i in 1..=a.len() {
        cur[0] = i;
        let mut row_min = cur[0];
        for j in 1..=b.len() {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            cur[j] = (prev[j] + 1).min(cur[j - 1] + 1).min(prev[j - 1] + cost);
            row_min = row_min.min(cur[j]);
        }
        if row_min > max {
            return None;
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    (prev[b.len()] <= max).then_some(prev[b.len()])
}

/// Candidate corrections: dictionary words and the page's own words within edit distance 2,
/// nearest first (ties alphabetical), at most five, never the word itself.
fn suggestions(text: &str, dictionary: &BTreeSet<String>, page_words: &[PlacedWord]) -> Vec<String> {
    let lower = text.to_lowercase();
    let mut out: Vec<(usize, String)> = Vec::new();
    let mut consider = |candidate: &str| {
        let c = candidate.to_lowercase();
        if c.is_empty() || c == lower {
            return;
        }
        if let Some(d) = edit_distance_within(&lower, &c, 2) {
            out.push((d, candidate.to_owned()));
        }
    };
    for w in dictionary {
        consider(w);
    }
    for w in page_words {
        consider(&w.text);
    }
    out.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    out.dedup_by(|a, b| a.1 == b.1);
    out.truncate(5);
    out.into_iter().map(|(_, s)| s).collect()
}

impl Review {
    fn new(doc: DocId, guard: OcrGuard, editable: bool, settings: OcrSettings, pages: Vec<OcrPage>, dictionary_dir: Option<PathBuf>) -> Self {
        let language = settings.language.clone();
        let mut r = Review {
            doc,
            guard,
            editable,
            settings,
            pages,
            removed: BTreeSet::new(),
            verified: BTreeSet::new(),
            verified_pages: BTreeSet::new(),
            dictionary: BTreeSet::new(),
            applied_pages: BTreeSet::new(),
            history: Vec::new(),
            dictionary_dir,
            language,
            message: String::new(),
            failed: false,
            reread: None,
        };
        let read = r.pages.iter().filter(|p| p.skipped.is_none()).count();
        let words: usize = r.pages.iter().map(|p| p.words.len()).sum();
        let total = r.pages.len();
        r.message = if words == 0 {
            "OCR complete — no text recognized on this page.".into()
        } else {
            format!("Read {words} words on {read} of {total} pages")
        };
        r.load_dictionary();
        r
    }

    fn page(&self, page: usize) -> Option<&OcrPage> {
        self.pages.iter().find(|p| p.page == page)
    }

    fn page_mut(&mut self, page: usize) -> Option<&mut OcrPage> {
        self.pages.iter_mut().find(|p| p.page == page)
    }

    fn word(&self, key: (usize, usize)) -> Option<&PlacedWord> {
        self.page(key.0).and_then(|p| p.words.get(key.1))
    }

    fn is_verified(&self, key: (usize, usize)) -> bool {
        self.verified.contains(&key) || self.verified_pages.contains(&key.0)
    }

    /// A Low-band word the reviewer has not dealt with (upstream `is_uncertain`): not removed,
    /// not verified (itself or its page), not in the dictionary. A corrected word stays
    /// uncertain by its original confidence.
    fn is_uncertain(&self, key: (usize, usize)) -> bool {
        if self.removed.contains(&key) || self.is_verified(key) {
            return false;
        }
        let Some(w) = self.word(key) else { return false };
        if w.text.trim().is_empty() || self.dictionary.contains(&w.text.to_lowercase()) {
            return false;
        }
        pdfcraft_engine::ocr::is_suspect(w.confidence)
    }

    fn is_corrected(&self, key: (usize, usize)) -> bool {
        for op in self.history.iter().rev() {
            match op {
                Op::Corrected { key: k, .. } if *k == key => return true,
                Op::Region { page, .. } | Op::PageCleared { page, .. } if *page == key.0 => return false,
                _ => {}
            }
        }
        false
    }

    fn uncertain(&self) -> Vec<(usize, usize)> {
        self.pages.iter().flat_map(|pg| (0..pg.words.len()).map(move |i| (pg.page, i))).filter(|k| self.is_uncertain(*k)).collect()
    }

    fn live(&self, key: (usize, usize), w: &PlacedWord) -> bool {
        !w.text.trim().is_empty() && !self.removed.contains(&key)
    }

    fn word_count(&self) -> usize {
        self.pages.iter().map(|pg| pg.words.iter().enumerate().filter(|(i, w)| self.live((pg.page, *i), w)).count()).sum()
    }

    fn suspect_count(&self) -> usize {
        self.pages
            .iter()
            .map(|pg| {
                pg.words
                    .iter()
                    .enumerate()
                    .filter(|(i, w)| {
                        self.live((pg.page, *i), w) && !self.dictionary.contains(&w.text.to_lowercase()) && pdfcraft_engine::ocr::is_suspect(w.confidence)
                    })
                    .count()
            })
            .sum()
    }

    fn verified_fraction(&self) -> f32 {
        let (mut yes, mut all) = (0usize, 0usize);
        for pg in &self.pages {
            for (i, w) in pg.words.iter().enumerate() {
                if !self.live((pg.page, i), w) {
                    continue;
                }
                all += 1;
                if self.is_verified((pg.page, i)) {
                    yes += 1;
                }
            }
        }
        if all == 0 { 0.0 } else { yes as f32 / all as f32 }
    }

    fn correct(&mut self, key: (usize, usize), text: &str) -> bool {
        if self.word(key).is_none() {
            return false;
        }
        if text.trim().is_empty() {
            return self.set_removed(key, true);
        }
        let Some(w) = self.page_mut(key.0).and_then(|p| p.words.get_mut(key.1)) else { return false };
        if w.text == text {
            return false;
        }
        let before = std::mem::replace(&mut w.text, text.to_string());
        self.history.push(Op::Corrected { key, before });
        true
    }

    fn set_removed(&mut self, key: (usize, usize), removed: bool) -> bool {
        if self.word(key).is_none() || self.removed.contains(&key) == removed {
            return false;
        }
        if removed {
            self.removed.insert(key);
            self.history.push(Op::Removed { key });
        } else {
            self.removed.remove(&key);
            self.history.push(Op::Restored { key });
        }
        true
    }

    fn set_word_verified(&mut self, key: (usize, usize), on: bool) -> bool {
        if self.word(key).is_none() || self.verified.contains(&key) == on {
            return false;
        }
        if on {
            self.verified.insert(key);
        } else {
            self.verified.remove(&key);
        }
        self.history.push(Op::WordVerified { key, on });
        true
    }

    fn set_page_verified(&mut self, page: usize, on: bool) -> bool {
        if self.page(page).is_none() || self.verified_pages.contains(&page) == on {
            return false;
        }
        if on {
            self.verified_pages.insert(page);
        } else {
            self.verified_pages.remove(&page);
        }
        self.history.push(Op::PageVerified { page, on });
        true
    }

    /// Validate the whole file and write it before the review changes.
    fn updated_dictionary(&self, add: &[&str], remove: &[&str]) -> Result<(BTreeSet<String>, bool), String> {
        use pdfcraft_engine::ocr::dictionary;
        let path = self.dictionary_dir.as_ref().map(|dir| dictionary_path(dir, &self.language)).transpose()?;
        let current = if let Some(path) = &path { read_dictionary(path)? } else { self.dictionary.iter().cloned().collect::<Vec<_>>().join("\n") };
        let before = dictionary::words(&current)?;
        let text = dictionary::update(&current, add, remove)?;
        let entries = dictionary::words(&text)?;
        let changed = before != entries;
        if let Some(path) = path.filter(|_| changed) {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            write_atomically(&path, text.as_bytes())?;
        }
        Ok((entries, changed))
    }

    fn load_dictionary(&mut self) {
        let Some(dir) = &self.dictionary_dir else { return };
        let path = match dictionary_path(dir, &self.language) {
            Ok(path) => path,
            Err(why) => {
                self.message = why;
                return;
            }
        };
        match read_dictionary(&path).and_then(|text| pdfcraft_engine::ocr::dictionary::words(&text)) {
            Ok(words) => self.dictionary = words,
            Err(why) => self.message = format!("OCR dictionary: {why}"),
        }
    }

    fn add_to_dictionary(&mut self, word: &str) -> bool {
        let lower = word.trim().to_lowercase();
        if lower.is_empty() || self.dictionary.contains(&lower) {
            return false;
        }
        match self.updated_dictionary(&[word], &[]) {
            Ok((entries, changed)) => {
                self.dictionary = entries;
                if changed {
                    self.history.push(Op::Dictionary { word: lower });
                }
                changed
            }
            Err(why) => {
                self.message = format!("OCR dictionary: {why}");
                false
            }
        }
    }

    fn take_page_keys(&mut self, page: usize) -> PageKeys {
        let take = |set: &mut BTreeSet<(usize, usize)>| {
            let on_page: Vec<usize> = set.iter().filter(|k| k.0 == page).map(|k| k.1).collect();
            set.retain(|k| k.0 != page);
            on_page
        };
        PageKeys { removed: take(&mut self.removed), verified: take(&mut self.verified) }
    }

    fn restore_page_keys(&mut self, page: usize, keys: PageKeys) {
        self.removed.retain(|k| k.0 != page);
        self.verified.retain(|k| k.0 != page);
        self.removed.extend(keys.removed.into_iter().map(|i| (page, i)));
        self.verified.extend(keys.verified.into_iter().map(|i| (page, i)));
    }

    fn undo(&mut self) -> bool {
        let Some(op) = self.history.pop() else { return false };
        match op {
            Op::Corrected { key, before } => {
                if let Some(w) = self.page_mut(key.0).and_then(|p| p.words.get_mut(key.1)) {
                    w.text = before;
                }
            }
            Op::Removed { key } => {
                self.removed.remove(&key);
            }
            Op::Restored { key } => {
                self.removed.insert(key);
            }
            Op::WordVerified { key, on } => {
                if on {
                    self.verified.remove(&key);
                } else {
                    self.verified.insert(key);
                }
            }
            Op::Dictionary { word } => match self.updated_dictionary(&[], &[&word]) {
                Ok((entries, _)) => self.dictionary = entries,
                Err(why) => {
                    self.message = format!("OCR dictionary: {why}");
                    self.history.push(Op::Dictionary { word });
                    return false;
                }
            },
            Op::Region { page, before, keys } | Op::PageCleared { page, before, keys } => {
                if let Some(p) = self.page_mut(page) {
                    p.words = before;
                }
                self.restore_page_keys(page, keys);
            }
            Op::PageVerified { page, on } => {
                if on {
                    self.verified_pages.remove(&page);
                } else {
                    self.verified_pages.insert(page);
                }
            }
        }
        true
    }

    fn reject_page(&mut self, page: usize) -> bool {
        let Some(pg) = self.page_mut(page) else { return false };
        if pg.words.is_empty() {
            return false;
        }
        let before = std::mem::take(&mut pg.words);
        let keys = self.take_page_keys(page);
        self.history.push(Op::PageCleared { page, before, keys });
        true
    }

    fn replace_page_words(&mut self, page: usize, words: Vec<PlacedWord>) -> bool {
        let Some(pg) = self.page_mut(page) else { return false };
        let before = std::mem::replace(&mut pg.words, words);
        let keys = self.take_page_keys(page);
        self.history.push(Op::Region { page, before, keys });
        true
    }

    /// Put a region re-read's `words` in place of the old words whose centres lie inside the
    /// drawn rectangle (`bbox`, user space). Kept words keep their marks; returns the first new
    /// word's key.
    fn replace_region_words(&mut self, page: usize, bbox: [f64; 4], words: Vec<PlacedWord>) -> Option<(usize, usize)> {
        let pg = self.page_mut(page)?;
        let before = pg.words.clone();
        let center = |w: &PlacedWord| [w.origin[0] + w.across[0] / 2.0 + w.up[0] / 2.0, w.origin[1] + w.across[1] / 2.0 + w.up[1] / 2.0];
        let mut moved = BTreeMap::new();
        let mut after: Vec<PlacedWord> = Vec::with_capacity(before.len().saturating_add(words.len()));
        for (i, w) in before.iter().enumerate() {
            let c = center(w);
            if !(c[0] >= bbox[0] && c[0] <= bbox[2] && c[1] >= bbox[1] && c[1] <= bbox[3]) {
                moved.insert(i, after.len());
                after.push(w.clone());
            }
        }
        let first_new = after.len();
        after.extend(words);
        pg.words = after;
        let keys = self.take_page_keys(page);
        let remap = |old: &[usize]| old.iter().filter_map(|i| moved.get(i).map(|&j| (page, j))).collect::<Vec<_>>();
        self.removed.extend(remap(&keys.removed));
        self.verified.extend(remap(&keys.verified));
        self.history.push(Op::Region { page, before, keys });
        Some((page, first_new))
    }

    /// The uncertain word after (or before) `from`, wrapping around.
    fn next_uncertain(&self, from: Option<(usize, usize)>, forward: bool) -> Option<(usize, usize)> {
        let list = self.uncertain();
        if list.is_empty() {
            return None;
        }
        let pos = from.and_then(|sel| list.iter().position(|k| *k == sel));
        match pos {
            Some(i) => list.get(if forward { (i + 1) % list.len() } else { (i + list.len() - 1) % list.len() }).copied(),
            None if forward => {
                // From a word that is not itself uncertain: the next one in reading order.
                from.and_then(|sel| list.iter().find(|k| **k > sel).copied()).or_else(|| list.first().copied())
            }
            None => from.and_then(|sel| list.iter().rev().find(|k| **k < sel).copied()).or_else(|| list.last().copied()),
        }
    }

    /// What Accept writes: the read pages with removed and empty words left out.
    fn live_pages(&self) -> Vec<OcrPage> {
        self.pages
            .iter()
            .map(|p| OcrPage {
                already_on_page: 0,
                page: p.page,
                skipped: p.skipped.clone(),
                notes: p.notes.clone(),
                words: p.words.iter().enumerate().filter(|(i, w)| self.live((p.page, *i), w)).map(|(_, w)| w.clone()).collect(),
            })
            .collect()
    }

    fn snapshot(&self, session: &pdfcraft_engine::Session) -> OcrReviewSnapshot {
        let info = session.get(self.doc).map(|d| d.info.pages.clone()).unwrap_or_default();
        let pages = self
            .pages
            .iter()
            .map(|pg| {
                let page_info = info.get(pg.page);
                OcrReviewPage {
                    page: u32_of(pg.page),
                    skipped: pg.skipped.clone(),
                    verified: self.verified_pages.contains(&pg.page),
                    applied: self.applied_pages.contains(&pg.page),
                    words: pg
                        .words
                        .iter()
                        .enumerate()
                        .map(|(i, w)| {
                            let key = (pg.page, i);
                            let quad = page_info.map(|p| word_quad(w, p)).unwrap_or_default();
                            OcrReviewWord {
                                text: w.text.clone(),
                                confidence: w.confidence.unwrap_or(-1.0),
                                source: w.source.clone(),
                                rect: page_info.map(|p| super::word_rect(w, p)).unwrap_or_default(),
                                quad,
                                removed: self.removed.contains(&key),
                                verified: self.is_verified(key),
                                word_verified: self.verified.contains(&key),
                                corrected: self.is_corrected(key),
                                uncertain: self.is_uncertain(key),
                                suspect: pdfcraft_engine::ocr::is_suspect(w.confidence),
                            }
                        })
                        .collect(),
                }
            })
            .collect();
        OcrReviewSnapshot {
            pages,
            word_count: u32_of(self.word_count()),
            suspect_count: u32_of(self.suspect_count()),
            verified_percent: (self.verified_fraction() * 100.0).round() as u32,
            message: self.message.clone(),
            failed: self.failed,
            can_undo: !self.history.is_empty(),
            rereading: self.reread.is_some(),
            editable: self.editable,
            language: self.language.clone(),
        }
    }
}

/// A word's four corners in page view space, in order (origin, across, across+up, up).
fn word_quad(w: &PlacedWord, info: &pdfcraft_render::PageInfo) -> Vec<f32> {
    let pts = [
        w.origin,
        [w.origin[0] + w.across[0], w.origin[1] + w.across[1]],
        [w.origin[0] + w.across[0] + w.up[0], w.origin[1] + w.across[1] + w.up[1]],
        [w.origin[0] + w.up[0], w.origin[1] + w.up[1]],
    ];
    pts.iter().flat_map(|p| info.user_to_view(p[0] as f32, p[1] as f32)).collect()
}

/// A recognized word as the review shows it.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrReviewWord {
    pub text: String,
    /// 0–100, or -1 when the engine reported none.
    pub confidence: f32,
    /// The engine that read it.
    pub source: String,
    /// [x0, y0, x1, y1] in page view space (points, y down).
    pub rect: Vec<f32>,
    /// The four corners in view space (8 numbers).
    pub quad: Vec<f32>,
    pub removed: bool,
    /// Vouched for: itself, or its page.
    pub verified: bool,
    /// Vouched for itself (the inspector's Verified box).
    pub word_verified: bool,
    pub corrected: bool,
    /// Asks for review (Next / Previous uncertain).
    pub uncertain: bool,
    /// In the Low confidence band.
    pub suspect: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrReviewPage {
    pub page: u32,
    pub skipped: Option<String>,
    pub verified: bool,
    /// Applied with "Accept entire page".
    pub applied: bool,
    pub words: Vec<OcrReviewWord>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrReviewSnapshot {
    pub pages: Vec<OcrReviewPage>,
    /// Live words (not removed, not empty).
    pub word_count: u32,
    /// LOW-CONFIDENCE WORDS.
    pub suspect_count: u32,
    /// VERIFIED %.
    pub verified_percent: u32,
    /// The status line.
    pub message: String,
    /// The last step failed (RecoverableError): the message names why.
    pub failed: bool,
    pub can_undo: bool,
    /// A page or region re-read is running (Cancel re-read).
    pub rereading: bool,
    pub editable: bool,
    /// The captured recognition language (the dictionary's).
    pub language: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct OcrWordKey {
    pub page: u32,
    pub word: u32,
}

/// What a review step changed: the review, and the document when words were applied.
#[derive(Clone, Debug, uniffi::Record)]
pub struct OcrReviewStep {
    pub snapshot: OcrReviewSnapshot,
    /// Something to say in a toast.
    pub toast: Option<String>,
    pub summary: Option<DocumentSummary>,
    /// The word to select (the first new word of a region re-read).
    pub select: Option<OcrWordKey>,
    /// The re-read finished (or was discarded) since the last poll.
    pub reread_done: bool,
}

fn key_of(page: u32, word: u32) -> (usize, usize) {
    (usize_of(page), usize_of(word))
}

impl Engine {
    fn with_review<T>(&self, review: u64, f: impl FnOnce(&mut Review, &mut pdfcraft_engine::Session) -> Result<T, BridgeError>) -> Result<T, BridgeError> {
        let mut session = self.lock()?;
        let mut all = reviews().lock().map_err(|_| BridgeError::Internal)?;
        let r = all.get_mut(&review).ok_or_else(|| edit_err("The review is no longer open."))?;
        f(r, &mut session)
    }

    fn review_step(&self, review: u64, f: impl FnOnce(&mut Review) -> Option<String>) -> Result<OcrReviewStep, BridgeError> {
        self.with_review(review, |r, s| {
            r.failed = false;
            let toast = f(r);
            Ok(OcrReviewStep { snapshot: r.snapshot(s), toast, summary: None, select: None, reread_done: false })
        })
    }

    /// Open a test review over `pages` of `document` (no recognition needed).
    #[cfg(test)]
    pub(crate) fn ocr_review_open_pages(&self, document: u64, pages: Vec<OcrPage>, settings: OcrSettings, dictionary_dir: Option<PathBuf>) -> Result<u64, BridgeError> {
        let guard = self.lock()?.ocr_guard(doc(document)).ok_or(BridgeError::NoDocument)?;
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1 << 40);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let review = Review::new(doc(document), guard, false, settings, pages, dictionary_dir);
        reviews().lock().map_err(|_| BridgeError::Internal)?.insert(id, review);
        Ok(id)
    }
}

#[uniffi::export]
impl Engine {
    /// Start reviewing a finished recognition (`job_id` from `start_ocr`): the review keeps the
    /// job's words and is addressed by the same id. `dictionary_dir` holds the per-language
    /// user dictionaries (`ocr-dictionary-<language>.txt`); `None` keeps the dictionary in memory.
    pub fn ocr_review_open(&self, job_id: u64, options: super::OcrOptions, dictionary_dir: Option<String>) -> Result<OcrReviewSnapshot, BridgeError> {
        let JobResult::Ocr { doc: id, guard, editable, result } = take_result(job_id)? else { return Err(edit_err("That task has no recognized text.")) };
        let found = result.map_err(edit_err)?;
        let review = Review::new(id, guard, editable, super::ocr_settings(&options), found, dictionary_dir.map(PathBuf::from));
        let session = self.lock()?;
        let snapshot = review.snapshot(&session);
        reviews().lock().map_err(|_| BridgeError::Internal)?.insert(job_id, review);
        Ok(snapshot)
    }

    /// The review as it stands.
    pub fn ocr_review_state(&self, review: u64) -> Result<OcrReviewSnapshot, BridgeError> {
        self.with_review(review, |r, s| Ok(r.snapshot(s)))
    }

    /// Commit the correction field (Enter): new text, or an empty commit removes the word.
    pub fn ocr_review_correct(&self, review: u64, page: u32, word: u32, text: String) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            r.correct(key_of(page, word), &text);
            None
        })
    }

    /// Remove (strike out) or restore a word.
    pub fn ocr_review_set_removed(&self, review: u64, page: u32, word: u32, removed: bool) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            r.set_removed(key_of(page, word), removed);
            None
        })
    }

    /// The inspector's Verified box for one word.
    pub fn ocr_review_set_word_verified(&self, review: u64, page: u32, word: u32, on: bool) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            r.set_word_verified(key_of(page, word), on);
            None
        })
    }

    /// Page verified (Ctrl+T).
    pub fn ocr_review_set_page_verified(&self, review: u64, page: u32, on: bool) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            r.set_page_verified(usize_of(page), on);
            None
        })
    }

    /// "+ Dictionary": the word's text joins the captured language's user dictionary.
    pub fn ocr_review_add_to_dictionary(&self, review: u64, page: u32, word: u32) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            let text = r.word(key_of(page, word)).map(|w| w.text.clone()).unwrap_or_default();
            r.add_to_dictionary(&text).then(|| format!("Added “{}” to the dictionary", text.trim()))
        })
    }

    /// Undo the last review change (Ctrl+Z, the inspector's Undo).
    pub fn ocr_review_undo(&self, review: u64) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| {
            r.undo();
            None
        })
    }

    /// "Reject entire page": clear the page's words (undoable in the review).
    pub fn ocr_review_reject_page(&self, review: u64, page: u32) -> Result<OcrReviewStep, BridgeError> {
        self.review_step(review, |r| r.reject_page(usize_of(page)).then(|| "The page's words were cleared (undo in the panel)".to_string()))
    }

    /// "Accept entire page": the page's live words become one undoable step on the document;
    /// the final Accept never writes the page again.
    pub fn ocr_review_accept_page(&self, review: u64, page: u32) -> Result<OcrReviewStep, BridgeError> {
        let page = usize_of(page);
        let (step, document) = self.with_review(review, |r, s| {
            r.failed = false;
            let mut toast = None;
            let mut applied = false;
            if let Some(pg) = r.live_pages().into_iter().find(|p| p.page == page) {
                if pg.words.is_empty() {
                    r.failed = true;
                    r.message = "no words are left to apply on this page".into();
                    toast = Some(r.message.clone());
                } else if !r.applied_pages.contains(&page) {
                    match s.apply_ocr_checked(r.doc, &[pg], &r.guard) {
                        Ok(n) => {
                            r.applied_pages.insert(page);
                            if let Some(g) = s.ocr_guard(r.doc) {
                                r.guard = g;
                            }
                            applied = true;
                            toast = Some(format!("The page's words were applied as one undoable step ({n} words)"));
                        }
                        Err(why) => {
                            r.failed = true;
                            r.message = why.clone();
                            toast = Some(why);
                        }
                    }
                }
            }
            let step = OcrReviewStep { snapshot: r.snapshot(s), toast, summary: None, select: None, reread_done: false };
            Ok((step, applied.then_some(r.doc.0)))
        })?;
        let summary = document.map(|d| self.summary_of(d)).transpose()?;
        Ok(OcrReviewStep { summary, ..step })
    }

    /// The uncertain word after (`forward`) or before the selection, wrapping (F8 / Shift+F8).
    pub fn ocr_review_next_uncertain(&self, review: u64, from: Option<OcrWordKey>, forward: bool) -> Result<Option<OcrWordKey>, BridgeError> {
        self.with_review(review, |r, _| {
            Ok(r.next_uncertain(from.map(|k| key_of(k.page, k.word)), forward).map(|(p, w)| OcrWordKey { page: u32_of(p), word: u32_of(w) }))
        })
    }

    /// Suggestions for a word: dictionary words and the page's words within edit distance 2.
    pub fn ocr_review_suggestions(&self, review: u64, page: u32, word: u32) -> Result<Vec<String>, BridgeError> {
        self.with_review(review, |r, _| {
            let key = key_of(page, word);
            let Some(w) = r.word(key) else { return Ok(Vec::new()) };
            Ok(suggestions(&w.text, &r.dictionary, &r.page(key.0).map(|p| p.words.clone()).unwrap_or_default()))
        })
    }

    /// Re-read a whole page (`region` `None`) or a drawn region (view-space [x0, y0, x1, y1]) in
    /// the background; [`Engine::ocr_review_poll`] applies the reading when it lands. An empty
    /// or off-page region is refused before anything runs.
    pub fn ocr_review_reread(&self, review: u64, page: u32, region: Option<Vec<f32>>) -> Result<OcrReviewStep, BridgeError> {
        let page = usize_of(page);
        let region: Option<[f32; 4]> = match region.as_deref() {
            None => None,
            Some(&[a, b, c, d]) => Some([a.min(c), b.min(d), a.max(c), b.max(d)]),
            Some(_) => return Err(edit_err("a region needs four numbers")),
        };
        self.with_review(review, |r, s| {
            if r.reread.is_some() {
                return Err(edit_err("A re-read is already running."));
            }
            let mut job = s.ocr_job(r.doc, &[page], r.settings.clone()).ok_or_else(|| edit_err("the document is no longer open"))?;
            if let Some(region) = region {
                let info = s.get(r.doc).and_then(|d| d.info.pages.get(page)).ok_or_else(|| edit_err("the page is gone"))?;
                let scale = job.render_scale(page);
                let (w, h) = (info.width * scale, info.height * scale);
                let px = [region[0] * scale, region[1] * scale, region[2] * scale, region[3] * scale];
                if clamp_region(px, w.max(1.0) as u32, h.max(1.0) as u32).is_none() {
                    return Err(edit_err("the selected region is empty or outside the page"));
                }
                job.settings.region = Some(px);
            }
            let is_region = region.is_some();
            let progress = Arc::new(Mutex::new(RereadProgress::default()));
            let p = progress.clone();
            let work = move || {
                let outcome = pdfcraft_engine::guard(|| {
                    crate::platform_ocr::recognizers(&job.settings).and_then(|rec| {
                        let found = job.run(&rec, |_, _| !p.lock().map(|s| s.cancel).unwrap_or(false));
                        let words: Vec<PlacedWord> = found.into_iter().flat_map(|pg| pg.words).collect();
                        if words.is_empty() {
                            Err(if is_region {
                                "the region re-read found no text; the existing words are unchanged".to_string()
                            } else {
                                "the re-read found no text; the existing words are unchanged".to_string()
                            })
                        } else {
                            Ok(words)
                        }
                    })
                });
                let result = outcome.unwrap_or_else(|panic| Err(format!("The re-read stopped unexpectedly: {panic}")));
                if let Ok(mut s) = p.lock() {
                    s.result = Some(result);
                }
            };
            if let Err(e) = std::thread::Builder::new().name("maestro-ocr-reread".into()).spawn(work) {
                return Err(io(e));
            }
            r.failed = false;
            r.message = if is_region { "Re-reading the region…".into() } else { "Re-reading the page…".into() };
            r.reread = Some(Reread { page, region, progress });
            Ok(OcrReviewStep { snapshot: r.snapshot(s), toast: None, summary: None, select: None, reread_done: false })
        })
    }

    /// "Cancel re-read": the reading is thrown away when it lands; the words stay.
    pub fn ocr_review_cancel_reread(&self, review: u64) -> Result<(), BridgeError> {
        self.with_review(review, |r, _| {
            if let Some(rr) = &r.reread
                && let Ok(mut s) = rr.progress.lock()
            {
                s.cancel = true;
            }
            Ok(())
        })
    }

    /// Apply a finished re-read (call while one runs): a page re-read replaces the page's
    /// words, a region re-read the words inside the region. A cancel, an empty reading or a
    /// document that changed meanwhile keeps the words.
    pub fn ocr_review_poll(&self, review: u64) -> Result<OcrReviewStep, BridgeError> {
        self.with_review(review, |r, s| {
            let mut step = OcrReviewStep { snapshot: r.snapshot(s), toast: None, summary: None, select: None, reread_done: false };
            let Some(rr) = &r.reread else { return Ok(step) };
            let (cancelled, result) = match rr.progress.lock() {
                Ok(mut p) => (p.cancel, p.result.take()),
                Err(_) => return Err(BridgeError::Internal),
            };
            let Some(result) = result else { return Ok(step) };
            let (page, region) = (rr.page, rr.region);
            r.reread = None;
            step.reread_done = true;
            if cancelled {
                r.message = "The re-read was cancelled; the words are unchanged".into();
            } else if let Some(why) = s.stale_reason(&r.guard) {
                r.failed = true;
                r.message = why.clone();
                step.toast = Some(why);
            } else {
                match result {
                    Err(why) => {
                        r.failed = true;
                        r.message = why.clone();
                        step.toast = Some(why);
                    }
                    Ok(words) => {
                        let done = match region {
                            Some(rv) => match s.get(r.doc).and_then(|d| d.info.pages.get(page)).cloned() {
                                Some(info) => {
                                    let corners = [
                                        info.view_to_user(rv[0], rv[1]),
                                        info.view_to_user(rv[2], rv[3]),
                                        info.view_to_user(rv[0], rv[3]),
                                        info.view_to_user(rv[2], rv[1]),
                                    ];
                                    let xs = corners.map(|c| f64::from(c[0]));
                                    let ys = corners.map(|c| f64::from(c[1]));
                                    let bbox = [
                                        xs.iter().copied().fold(f64::INFINITY, f64::min),
                                        ys.iter().copied().fold(f64::INFINITY, f64::min),
                                        xs.iter().copied().fold(f64::NEG_INFINITY, f64::max),
                                        ys.iter().copied().fold(f64::NEG_INFINITY, f64::max),
                                    ];
                                    step.select = r.replace_region_words(page, bbox, words).map(|(p, w)| OcrWordKey { page: u32_of(p), word: u32_of(w) });
                                    step.select.map(|_| "The region was read again; its words were replaced (undo in the panel)")
                                }
                                None => None,
                            },
                            None => r.replace_page_words(page, words).then_some("The page was read again; its words were replaced (undo in the panel)"),
                        };
                        match done {
                            Some(msg) => {
                                r.message = msg.into();
                                step.toast = Some(msg.into());
                            }
                            None => {
                                r.failed = true;
                                r.message = "the page is gone".into();
                                step.toast = Some(r.message.clone());
                            }
                        }
                    }
                }
            }
            step.snapshot = r.snapshot(s);
            Ok(step)
        })
    }

    /// Accept the review in the toolbar's Output (upstream reads the draft at Accept):
    /// searchable (`editable` false) applies the live words not yet applied page by page as one
    /// undoable step; editable text writes the new document to `editable_path`. A refusal (no
    /// words, a changed document) keeps the review open with the reason.
    pub fn ocr_review_accept(&self, review: u64, editable: bool, editable_path: Option<String>) -> Result<OcrOutcome, BridgeError> {
        let (outcome, close) = self.with_review(review, |r, s| {
            r.failed = false;
            if editable {
                let path = editable_path.clone().ok_or_else(|| edit_err("Choose where to save the editable document."))?;
                if let Some(why) = s.stale_reason(&r.guard) {
                    r.failed = true;
                    r.message = why.clone();
                    return Ok((OcrOutcome { message: why, summary: None, review: true, failed: true }, false));
                }
                let pages = r.live_pages();
                if pages.iter().map(|p| p.words.len()).sum::<usize>() == 0 {
                    let why = "no words are left to write: every word was removed or empty".to_string();
                    r.failed = true;
                    r.message = why.clone();
                    return Ok((OcrOutcome { message: why, summary: None, review: true, failed: true }, false));
                }
                let bytes = match s.editable_ocr_bytes(r.doc, &pages) {
                    Ok(b) => b,
                    Err(why) => {
                        r.failed = true;
                        r.message = why.clone();
                        return Ok((OcrOutcome { message: why, summary: None, review: true, failed: true }, false));
                    }
                };
                crate::document::replace_file(path.as_ref(), bytes.as_slice()).map_err(|e| io(format!("Couldn't write {path}: {e}")))?;
                let name = Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or(path);
                return Ok((OcrOutcome { message: format!("Wrote {name}"), summary: None, review: false, failed: false }, true));
            }
            let applied = &r.applied_pages;
            let pages: Vec<OcrPage> = r.live_pages().into_iter().filter(|p| !applied.contains(&p.page)).collect();
            let words = pages.iter().map(|p| p.words.len()).sum::<usize>();
            if words == 0 {
                if !applied.is_empty() {
                    return Ok((OcrOutcome { message: String::new(), summary: None, review: false, failed: false }, true));
                }
                let why = "no words are left to apply: every word was removed or empty".to_string();
                r.failed = true;
                r.message = why.clone();
                return Ok((OcrOutcome { message: why, summary: None, review: true, failed: true }, false));
            }
            match s.apply_ocr_checked(r.doc, &pages, &r.guard) {
                Ok(n) => Ok((OcrOutcome { message: format!("Recognized text applied ({n} words, one undoable step)"), summary: None, review: false, failed: false }, true)),
                Err(why) => {
                    r.failed = true;
                    r.message = why.clone();
                    Ok((OcrOutcome { message: why, summary: None, review: true, failed: true }, false))
                }
            }
        })?;
        let mut outcome = outcome;
        if close {
            let document = reviews().lock().map_err(|_| BridgeError::Internal)?.remove(&review).map(|r| r.doc.0);
            if let Some(d) = document.filter(|_| !outcome.message.starts_with("Wrote ")) {
                outcome.summary = Some(self.summary_of(d)?);
            }
        }
        Ok(outcome)
    }

    /// Reject (or leave) the review: its words are thrown away; a running re-read is dropped.
    pub fn ocr_review_close(&self, review: u64) {
        if let Ok(mut all) = reviews().lock()
            && let Some(r) = all.remove(&review)
            && let Some(rr) = r.reread
            && let Ok(mut p) = rr.progress.lock()
        {
            p.cancel = true;
        }
    }
}

/// DEBUG builds only (screenshots of the review without recognition models): a review of the
/// first page whose words are the page's own text, with made-up confidences in every band.
#[cfg(debug_assertions)]
#[uniffi::export]
impl Engine {
    pub fn ocr_review_demo(&self, document: u64) -> Result<u64, BridgeError> {
        let (guard, words) = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let info = d.info.pages.first().ok_or_else(|| edit_err("the document has no pages"))?.clone();
            let text = super::cached_page_text(document, d, 0)?.ok_or_else(|| edit_err("the first page has no text"))?;
            let mut words = Vec::new();
            let mut i = 0;
            while i < text.glyphs.len() {
                // A word runs to the next word break or line.
                let mut end = i + 1;
                while end < text.glyphs.len()
                    && !text.space_before.get(end).copied().unwrap_or(true)
                    && text.line_of.get(end) == text.line_of.get(i)
                    && !text.glyphs[end].text.trim().is_empty()
                {
                    end += 1;
                }
                let range = i..end;
                let word = text.text_of(range.clone());
                if !word.trim().is_empty() {
                    let r = range.clone().filter_map(|g| text.glyphs.get(g)).fold([f32::MAX, f32::MAX, f32::MIN, f32::MIN], |a, g| {
                        [a[0].min(g.rect[0]), a[1].min(g.rect[1]), a[2].max(g.rect[2]), a[3].max(g.rect[3])]
                    });
                    let bl = info.view_to_user(r[0], r[3]);
                    let tr = info.view_to_user(r[2], r[1]);
                    let n = words.len();
                    let confidence = [96.0, 91.0, 84.0, 58.0, 99.0, 75.0, 93.0, 41.0][n % 8];
                    words.push(PlacedWord {
                        text: word.trim().to_string(),
                        origin: [f64::from(bl[0]), f64::from(bl[1])],
                        across: [f64::from(tr[0] - bl[0]), 0.0],
                        up: [0.0, f64::from(tr[1] - bl[1])],
                        confidence: Some(confidence),
                        source: "ocrs".into(),
                    });
                }
                i = range.end.max(i + 1);
                if words.len() >= 400 {
                    break;
                }
            }
            (session.ocr_guard(doc(document)).ok_or(BridgeError::NoDocument)?, words)
        };
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1 << 41);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let pages = vec![OcrPage { page: 0, words, already_on_page: 0, skipped: None, notes: Vec::new() }];
        let settings = super::ocr_settings(&super::ocr_defaults());
        reviews().lock().map_err(|_| BridgeError::Internal)?.insert(id, Review::new(doc(document), guard, false, settings, pages, None));
        Ok(id)
    }
}

/// Drop the reviews of a document that was closed (their words can no longer be applied).
#[uniffi::export]
pub fn ocr_reviews_forget_document(document: u64) {
    if let Ok(mut all) = reviews().lock() {
        all.retain(|_, r| {
            let keep = r.doc != doc_id(document);
            if !keep
                && let Some(rr) = &r.reread
                && let Ok(mut p) = rr.progress.lock()
            {
                p.cancel = true;
            }
            keep
        });
    }
}

fn doc_id(document: u64) -> DocId {
    crate::doc(document)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn word(text: &str, x: f64, conf: Option<f32>) -> PlacedWord {
        PlacedWord { text: text.into(), origin: [x, 700.0], across: [30.0, 0.0], up: [0.0, 12.0], confidence: conf, source: "ocrs".into() }
    }

    fn fixture() -> String {
        format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
    }

    fn look() -> super::super::RedactLook {
        super::super::RedactLook {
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

    fn open(engine: &Engine, words: Vec<PlacedWord>, dir: Option<PathBuf>) -> (u64, u64) {
        let doc = engine.open_file(fixture(), None).unwrap();
        let page = OcrPage { page: 0, words, already_on_page: 0, skipped: None, notes: Vec::new() };
        let settings = super::super::ocr_settings(&super::super::ocr_defaults());
        (engine.ocr_review_open_pages(doc.id, vec![page], settings, dir).unwrap(), doc.id)
    }

    #[test]
    fn corrections_removals_and_verifications_undo_in_order() {
        let engine = Engine::new();
        let (r, _) = open(&engine, vec![word("Helo", 50.0, Some(40.0)), word("world", 90.0, Some(95.0)), word("teh", 130.0, Some(30.0))], None);
        let s = engine.ocr_review_state(r).unwrap();
        assert_eq!((s.word_count, s.suspect_count, s.verified_percent), (3, 2, 0));
        assert!(s.pages[0].words[0].uncertain && !s.pages[0].words[1].uncertain);
        assert_eq!(s.pages[0].words[0].quad.len(), 8);
        // Correct, then an empty commit removes.
        let s = engine.ocr_review_correct(r, 0, 0, "Hello".into()).unwrap().snapshot;
        assert_eq!(s.pages[0].words[0].text, "Hello");
        assert!(s.pages[0].words[0].corrected && s.pages[0].words[0].uncertain, "a correction keeps the original confidence");
        let s = engine.ocr_review_correct(r, 0, 2, "  ".into()).unwrap().snapshot;
        assert!(s.pages[0].words[2].removed);
        assert_eq!(s.word_count, 2);
        let s = engine.ocr_review_set_word_verified(r, 0, 0, true).unwrap().snapshot;
        assert!(s.pages[0].words[0].verified && !s.pages[0].words[0].uncertain);
        assert_eq!(s.verified_percent, 50);
        let s = engine.ocr_review_set_page_verified(r, 0, true).unwrap().snapshot;
        assert_eq!(s.verified_percent, 100);
        // Undo walks back: page verified, word verified, removal, correction.
        for _ in 0..3 {
            engine.ocr_review_undo(r).unwrap();
        }
        let s = engine.ocr_review_undo(r).unwrap().snapshot;
        assert_eq!(s.pages[0].words[0].text, "Helo");
        assert!(!s.pages[0].words[2].removed && !s.can_undo);
        engine.ocr_review_close(r);
        assert!(engine.ocr_review_state(r).is_err());
    }

    #[test]
    fn uncertain_walk_wraps_and_suggestions_are_near_words() {
        let engine = Engine::new();
        let (r, _) = open(&engine, vec![word("Helo", 50.0, Some(40.0)), word("Hello", 90.0, Some(95.0)), word("teh", 130.0, Some(30.0))], None);
        let k = |p, w| OcrWordKey { page: p, word: w };
        assert_eq!(engine.ocr_review_next_uncertain(r, None, true).unwrap(), Some(k(0, 0)));
        assert_eq!(engine.ocr_review_next_uncertain(r, Some(k(0, 0)), true).unwrap(), Some(k(0, 2)));
        assert_eq!(engine.ocr_review_next_uncertain(r, Some(k(0, 2)), true).unwrap(), Some(k(0, 0)), "wraps");
        assert_eq!(engine.ocr_review_next_uncertain(r, Some(k(0, 0)), false).unwrap(), Some(k(0, 2)));
        assert_eq!(engine.ocr_review_next_uncertain(r, Some(k(0, 1)), true).unwrap(), Some(k(0, 2)));
        assert_eq!(engine.ocr_review_suggestions(r, 0, 0).unwrap(), vec!["Hello".to_string()]);
        engine.ocr_review_set_removed(r, 0, 0, true).unwrap();
        engine.ocr_review_set_removed(r, 0, 2, true).unwrap();
        assert_eq!(engine.ocr_review_next_uncertain(r, None, true).unwrap(), None);
        engine.ocr_review_close(r);
    }

    #[test]
    fn dictionary_words_persist_per_language_and_undo_removes_them() {
        let dir = std::env::temp_dir().join(format!("maestro-ocr-dict-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let engine = Engine::new();
        let (r, _) = open(&engine, vec![word("Maestro", 50.0, Some(40.0))], Some(dir.clone()));
        let step = engine.ocr_review_add_to_dictionary(r, 0, 0).unwrap();
        assert!(step.toast.is_some());
        assert!(!step.snapshot.pages[0].words[0].uncertain, "a dictionary word no longer asks for review");
        assert_eq!(step.snapshot.suspect_count, 0);
        let file = dir.join(format!("ocr-dictionary-{}.txt", super::super::ocr_defaults().language));
        assert!(std::fs::read_to_string(&file).unwrap().contains("maestro"));
        // A new review in the same language starts with it.
        let (r2, _) = open(&engine, vec![word("maestro", 50.0, Some(20.0))], Some(dir.clone()));
        assert_eq!(engine.ocr_review_state(r2).unwrap().suspect_count, 0);
        engine.ocr_review_undo(r).unwrap();
        assert!(!std::fs::read_to_string(&file).unwrap().contains("maestro"));
        engine.ocr_review_close(r);
        engine.ocr_review_close(r2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejecting_a_page_clears_it_and_undo_restores_marks() {
        let engine = Engine::new();
        let (r, _) = open(&engine, vec![word("one", 50.0, Some(95.0)), word("two", 90.0, Some(95.0))], None);
        engine.ocr_review_set_removed(r, 0, 1, true).unwrap();
        let step = engine.ocr_review_reject_page(r, 0).unwrap();
        assert!(step.toast.is_some());
        assert!(step.snapshot.pages[0].words.is_empty());
        let s = engine.ocr_review_undo(r).unwrap().snapshot;
        assert_eq!(s.pages[0].words.len(), 2);
        assert!(s.pages[0].words[1].removed);
        engine.ocr_review_close(r);
    }

    #[test]
    fn accepting_a_page_then_the_review_writes_each_page_once() {
        let engine = Engine::new();
        let (r, doc) = open(&engine, vec![word("Maestroword", 50.0, Some(95.0))], None);
        let step = engine.ocr_review_accept_page(r, 0).unwrap();
        assert!(step.summary.is_some(), "{:?}", step.toast);
        assert!(step.snapshot.pages[0].applied);
        let undo = step.summary.unwrap().undo_label;
        assert!(undo.is_some());
        // The page is already in the document: the final Accept writes nothing more and closes.
        let out = engine.ocr_review_accept(r, false, None).unwrap();
        assert!(!out.failed && !out.review, "{}", out.message);
        assert!(engine.ocr_review_state(r).is_err());
        let text = engine.document_text(doc).unwrap();
        assert_eq!(text.matches("Maestroword").count(), 1);
    }

    #[test]
    fn accept_refuses_an_empty_review_and_a_changed_document() {
        let engine = Engine::new();
        let (r, doc) = open(&engine, vec![word("gone", 50.0, Some(95.0))], None);
        engine.ocr_review_set_removed(r, 0, 0, true).unwrap();
        let out = engine.ocr_review_accept(r, false, None).unwrap();
        assert!(out.failed && out.review);
        assert!(engine.ocr_review_state(r).unwrap().failed);
        engine.ocr_review_set_removed(r, 0, 0, false).unwrap();
        // An edit made elsewhere makes the reading stale.
        engine.redact_pages(doc, vec![0], look()).unwrap();
        let out = engine.ocr_review_accept(r, false, None).unwrap();
        assert!(out.failed && out.review, "{}", out.message);
        // Re-reading checks the region before anything runs.
        assert!(engine.ocr_review_reread(r, 0, Some(vec![-50.0, -50.0, -40.0, -40.0])).is_err());
        assert!(engine.ocr_review_reread(r, 0, Some(vec![1.0, 2.0])).is_err());
        engine.ocr_review_close(r);
    }

    #[test]
    fn edit_distance_is_bounded() {
        assert_eq!(edit_distance_within("kitten", "sitting", 3), Some(3));
        assert_eq!(edit_distance_within("kitten", "sitting", 2), None);
        assert_eq!(edit_distance_within("abc", "abc", 2), Some(0));
    }
}
