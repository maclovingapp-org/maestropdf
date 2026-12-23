//! Home, Combine files and Create a PDF.
//!
//! Ports of the upstream app's `ui-egui/src/home/folders_ui.rs` (pinned folders), `workflows/create_ui.rs`
//! and `workflows/create_multiple_ui.rs` (Create a PDF), and, in [`combine`], the Combine files
//! list (`workflows/combine_ui/*`). Engine calls are the ones the egui UI makes.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::time::SystemTime;

use pdfcraft_engine::{ImageResolution, SourceKind};

#[allow(unused_imports)]
use crate::{BridgeError, DocumentSummary, Engine, doc};

mod combine;

// MARK: - Pinned folders (`home/folders_ui.rs`)

/// At most this many folders can be pinned.
pub const MAX_PINNED: u32 = 8;
/// Home shows this many of a folder's newest PDFs until "Show more" is clicked.
pub const SHOWN: u32 = 8;
/// A folder's listing keeps at most this many PDFs (its newest).
pub const MAX_LISTED: usize = 100;
/// Directory entries read per folder, so a huge folder can't stall the scan.
const MAX_ENTRIES: usize = 20_000;
/// Longest folder path accepted, from the picker or from settings.
const MAX_PATH_CHARS: usize = 4096;

#[derive(Clone, Debug, uniffi::Record)]
pub struct FolderLimits {
    pub max_pinned: u32,
    pub shown: u32,
    pub max_listed: u32,
    /// While Home shows, the folders are listed again at most this often (seconds).
    pub rescan_seconds: f64,
}

/// The pinned-folder limits upstream uses.
#[uniffi::export]
pub fn folder_limits() -> FolderLimits {
    FolderLimits { max_pinned: MAX_PINNED, shown: SHOWN, max_listed: MAX_LISTED as u32, rescan_seconds: 5.0 }
}

/// A PDF in a pinned folder.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FolderFile {
    pub name: String,
    pub path: String,
    pub size: u64,
    /// Seconds since 1970, when known.
    pub modified: Option<i64>,
}

/// What a pinned folder held when it was last listed.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct FolderListing {
    pub folder: String,
    /// Newest first (files without a modified time last), at most 100.
    pub files: Vec<FolderFile>,
    /// How many PDFs the folder holds; can be more than `files.len()`.
    pub total: u32,
    /// The folder couldn't be read (moved, no permission, drive or cloud sync offline).
    pub unavailable: bool,
}

pub(crate) fn unix_seconds(t: SystemTime) -> Option<i64> {
    match t.duration_since(SystemTime::UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_secs()).ok(),
        Err(e) => i64::try_from(e.duration().as_secs()).ok().map(|s| -s),
    }
}

/// `path` as a folder to pin: trimmed, without a trailing separator, and absolute; `None` if it
/// can't be one.
#[uniffi::export]
pub fn clean_folder_path(path: String) -> Option<String> {
    let path = path.trim();
    if path.is_empty() || path.chars().count() > MAX_PATH_CHARS || path.contains('\0') {
        return None;
    }
    let trimmed = path.trim_end_matches(['/', '\\']);
    let path = if trimmed.is_empty() || trimmed.ends_with(':') { path } else { trimmed };
    Path::new(path).is_absolute().then(|| path.to_string())
}

/// Restore pinned folders from settings: absolute paths only, without duplicates, at most 8.
#[uniffi::export]
pub fn restore_pinned_folders(folders: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for folder in folders.into_iter().filter_map(clean_folder_path) {
        if out.len() >= MAX_PINNED as usize {
            break;
        }
        if !out.contains(&folder) {
            out.push(folder);
        }
    }
    out
}

/// The PDFs directly inside `folder` (not its subfolders, and not hidden files), newest first.
#[uniffi::export]
pub fn list_pinned_folder(folder: String) -> FolderListing {
    let mut files = Vec::new();
    let Ok(entries) = std::fs::read_dir(&folder) else {
        return FolderListing { folder, files, total: 0, unavailable: true };
    };
    let mut times: Vec<Option<SystemTime>> = Vec::new();
    for entry in entries.flatten().take(MAX_ENTRIES) {
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = entry.path();
        if name.starts_with('.') || !path.extension().is_some_and(|e| e.eq_ignore_ascii_case("pdf")) {
            continue;
        }
        let Ok(meta) = std::fs::metadata(&path) else { continue };
        if meta.is_file() {
            let modified = meta.modified().ok();
            times.push(modified);
            files.push(FolderFile { name, path: path.to_string_lossy().into_owned(), size: meta.len(), modified: modified.and_then(unix_seconds) });
        }
    }
    let total = u32::try_from(files.len()).unwrap_or(u32::MAX);
    let mut both: Vec<(Option<SystemTime>, FolderFile)> = times.into_iter().zip(files).collect();
    // Newest first; files without a time last.
    both.sort_by(|(ta, a), (tb, b)| tb.cmp(ta).then_with(|| a.name.cmp(&b.name)));
    let mut files: Vec<FolderFile> = both.into_iter().map(|(_, f)| f).collect();
    files.truncate(MAX_LISTED);
    FolderListing { folder, files, total, unavailable: false }
}

/// The last part of `folder`'s path, for headings and messages.
#[uniffi::export]
pub fn folder_name(folder: String) -> String {
    Path::new(&folder).file_name().map_or_else(|| folder.clone(), |n| n.to_string_lossy().into_owned())
}

/// Where `folder` is, in words: "iCloud Drive", "OneDrive · Contoso", "Documents › Work", or the
/// parent path with the home folder as "~".
#[uniffi::export]
pub fn folder_location(folder: String, home: Option<String>) -> String {
    let home = home.or_else(|| std::env::var("HOME").ok());
    location_in(&folder, home.as_deref().map(Path::new))
}

fn location_in(folder: &str, home: Option<&Path>) -> String {
    let parent = Path::new(folder).parent().unwrap_or_else(|| Path::new(folder));
    let Some(rel) = home.and_then(|h| parent.strip_prefix(h).ok()) else {
        return parent.to_string_lossy().into_owned();
    };
    let parts: Vec<String> = rel.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    let refs: Vec<&str> = parts.iter().map(String::as_str).collect();
    let (place, skip) = match refs.as_slice() {
        [] => return "~".to_string(),
        ["Library", "Mobile Documents", "com~apple~CloudDocs", ..] => ("iCloud Drive".to_string(), 3),
        ["Library", "CloudStorage", drive, ..] => (cloud_drive(drive), 3),
        _ => (String::new(), 0),
    };
    let rest: Vec<&str> = refs.iter().skip(skip).copied().collect();
    match (place.is_empty(), rest.is_empty()) {
        (true, _) => rest.join(" › "),
        (false, true) => place,
        (false, false) => format!("{place} › {}", rest.join(" › ")),
    }
}

fn cloud_drive(folder: &str) -> String {
    let (provider, account) = folder.split_once('-').unwrap_or((folder, ""));
    let (provider, account) = match (provider, account.split_once('-')) {
        ("OneDrive", Some(("SharedLibraries", org))) => ("SharePoint", org),
        ("GoogleDrive", _) => ("Google Drive", account),
        _ => (provider, account),
    };
    let account = account.split('-').next().unwrap_or(account);
    let account: String = if account.chars().count() > 32 { account.chars().take(31).chain(['…']).collect() } else { account.to_string() };
    if account.is_empty() { provider.to_string() } else { format!("{provider} · {account}") }
}

// MARK: - Create a PDF (`create_ui.rs`, `create_multiple_ui.rs`)

/// A file picked for Create: its name and bytes.
#[derive(Clone, Debug, uniffi::Record)]
pub struct NamedFile {
    pub name: String,
    pub bytes: Vec<u8>,
}

/// The resolution choice of the "Create PDF from images" dialog.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum ImageResolutionChoice {
    /// Each image's embedded DPI; 72 DPI when it is absent.
    Image,
    /// One point per pixel.
    Default72,
    Custom { dpi: f64 },
}

/// What Create ▸ Multiple files made.
#[derive(Clone, Debug, uniffi::Record)]
pub struct CreatedFromMany {
    pub document: DocumentSummary,
    pub converted: u32,
    /// Files that couldn't be made into a PDF, by name.
    pub left_out: Vec<String>,
}

/// What Create ▸ Separate PDFs wrote.
#[derive(Clone, Debug, uniffi::Record)]
pub struct SeparateReport {
    pub written: u32,
    /// "name (why)" for each file left out.
    pub left_out: Vec<String>,
}

/// Whether a file of this name and content is an image or text file that Create converts (not
/// a PDF, not something unknown).
#[uniffi::export]
pub fn is_convertible(name: String, head: Vec<u8>) -> bool {
    matches!(pdfcraft_engine::source_kind(&name, &head), Some(SourceKind::Image | SourceKind::Text))
}

/// File extensions Create and Combine accept besides PDF.
#[uniffi::export]
pub fn convertible_extensions() -> Vec<String> {
    pdfcraft_engine::CONVERTIBLE.iter().map(|s| (*s).to_owned()).collect()
}

fn stem(name: &str) -> &str {
    name.rsplit_once('.').map_or(name, |(s, _)| s)
}

/// A user's file name as a plain file stem (`workflows/files.rs` `file_stem_from_user`).
pub(crate) fn file_stem_from_user(name: &str) -> String {
    let name = name.trim();
    let name =
        name.len().checked_sub(4).and_then(|i| name.get(i..).filter(|ext| ext.eq_ignore_ascii_case(".pdf")).and(name.get(..i))).unwrap_or(name);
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

impl Engine {
    /// Open new PDF bytes as an unsaved document and summarise it.
    pub(crate) fn open_created(&self, name: &str, bytes: Arc<Vec<u8>>) -> Result<DocumentSummary, BridgeError> {
        let id = {
            let mut session = self.lock()?;
            session.open_new(name, bytes).map_err(|e| BridgeError::Open { message: e.to_string() })?
        };
        self.summary_of(id.0)
    }
}

fn edit_error(e: pdfcraft_engine::EditError) -> BridgeError {
    BridgeError::Edit { message: e.to_string() }
}

#[uniffi::export]
impl Engine {
    /// Create ▸ Blank page: a new untitled one-page document of `width` × `height` points.
    pub fn create_blank(&self, width: f64, height: f64) -> Result<DocumentSummary, BridgeError> {
        let bytes = self.lock()?.create_blank(width, height, 1).map_err(edit_error)?;
        self.open_created("Untitled.pdf", bytes)
    }

    /// Open an image or text file as a new, unsaved PDF ("{stem}.pdf"), as Acrobat does.
    pub fn open_converted(&self, name: String, bytes: Vec<u8>) -> Result<DocumentSummary, BridgeError> {
        let created = self.lock()?.convert_to_pdf(&name, &Arc::new(bytes)).map_err(edit_error)?.1;
        self.open_created(&format!("{}.pdf", stem(&name)), created)
    }

    /// Create ▸ Images: one page per image, at the chosen resolution.
    pub fn create_from_images(&self, images: Vec<NamedFile>, resolution: ImageResolutionChoice) -> Result<DocumentSummary, BridgeError> {
        if images.is_empty() {
            return Err(BridgeError::Edit { message: "No images were chosen".into() });
        }
        let name = match images.as_slice() {
            [one] => format!("{}.pdf", stem(&one.name)),
            _ => "Images.pdf".to_string(),
        };
        let resolution = match resolution {
            ImageResolutionChoice::Image => ImageResolution::Embedded,
            ImageResolutionChoice::Default72 => ImageResolution::Dpi(72.0),
            ImageResolutionChoice::Custom { dpi } => ImageResolution::Dpi(dpi),
        };
        let images: Vec<(String, Vec<u8>)> = images.into_iter().map(|f| (f.name, f.bytes)).collect();
        let bytes = self.lock()?.create_from_images_with_resolution(&images, resolution).map_err(edit_error)?;
        self.open_created(&name, bytes)
    }

    /// Create ▸ Clipboard with an image on the clipboard (PNG bytes): one page, its size.
    pub fn create_from_clipboard_image(&self, png: Vec<u8>) -> Result<DocumentSummary, BridgeError> {
        let bytes = self.lock()?.create_from_images(&[("Clipboard.png".into(), png)]).map_err(edit_error)?;
        self.open_created("Clipboard.pdf", bytes)
    }

    /// Create ▸ Clipboard with text on the clipboard.
    pub fn create_from_clipboard_text(&self, text: String) -> Result<DocumentSummary, BridgeError> {
        let bytes = self.lock()?.create_from_text("Clipboard", &text).map_err(edit_error)?;
        self.open_created("Clipboard.pdf", bytes)
    }

    /// Create ▸ Multiple files: convert each file (read from `paths` in turn), join them in order and
    /// open the result unsaved, named after the first file ("Report merged.pdf"). A file that can't be converted is left out; a
    /// file that can't be read stops the run.
    pub fn create_from_many(&self, paths: Vec<String>) -> Result<CreatedFromMany, BridgeError> {
        let mut left_out = Vec::new();
        let mut converted = 0u32;
        let mut first: Option<String> = None;
        let bytes = {
            let session = self.lock()?;
            let mut files = paths.iter();
            let sources = std::iter::from_fn(|| {
                loop {
                    let path = files.next()?;
                    let name = Path::new(path).file_name().map_or_else(|| path.clone(), |n| n.to_string_lossy().into_owned());
                    match std::fs::read(path) {
                        Ok(bytes) => match session.convert_to_pdf(&name, &Arc::new(bytes)) {
                            Ok((_, pdf)) => {
                                converted += 1;
                                if first.is_none() {
                                    first = Some(stem(&name).to_string());
                                }
                                return Some(Ok((stem(&name).to_string(), pdf, None)));
                            }
                            Err(_) => left_out.push(name),
                        },
                        Err(e) => return Some(Err(BridgeError::Io { message: format!("Couldn't read {name}: {e}") })),
                    }
                }
            });
            match session.combine_each(sources) {
                Ok(Some(bytes)) => bytes,
                Ok(None) => {
                    return Err(BridgeError::Edit {
                        message: "None of those files can be made into a PDF; use PDFs, images or .txt files".into(),
                    });
                }
                Err(e) => return Err(e),
            }
        };
        let document = self.open_created(&combine::merged_name(first.as_deref()), bytes)?;
        Ok(CreatedFromMany { document, converted, left_out })
    }

    /// Create ▸ Separate PDFs: one PDF per non-PDF file, written into `folder` with unused names.
    pub fn create_separate(&self, paths: Vec<String>, folder: String) -> Result<SeparateReport, BridgeError> {
        let dir = Path::new(&folder);
        let mut used = HashSet::new();
        let mut written = 0u32;
        let mut left_out = Vec::new();
        for path in &paths {
            let name = Path::new(path).file_name().map_or_else(|| path.clone(), |n| n.to_string_lossy().into_owned());
            let bytes = match std::fs::read(path) {
                Ok(b) => b,
                Err(e) => {
                    left_out.push(format!("{name} ({e})"));
                    continue;
                }
            };
            let converted = self.lock()?.convert_to_pdf(&name, &Arc::new(bytes));
            let (kind, pdf) = match converted {
                Ok(c) => c,
                Err(e) => {
                    left_out.push(format!("{name} ({e})"));
                    continue;
                }
            };
            if kind == SourceKind::Pdf {
                left_out.push(format!("{name} (already a PDF)"));
                continue;
            }
            let base = file_stem_from_user(stem(&name));
            let base = if base.is_empty() { "document".to_string() } else { base };
            let mut output = None;
            for number in 1..10_000 {
                let filename = if number == 1 { format!("{base}.pdf") } else { format!("{base} ({number}).pdf") };
                let candidate = dir.join(&filename);
                if !used.contains(&filename.to_lowercase()) && !candidate.exists() {
                    used.insert(filename.to_lowercase());
                    output = Some((filename, candidate));
                    break;
                }
            }
            let Some((filename, target)) = output else {
                left_out.push(format!("{name} (no unused output name)"));
                continue;
            };
            match write_atomically(&target, &pdf) {
                Ok(()) => written += 1,
                Err(e) => left_out.push(format!("{filename} ({e})")),
            }
        }
        Ok(SeparateReport { written, left_out })
    }
}

/// Write `bytes` to `target` through a temporary file in the same folder.
fn write_atomically(target: &Path, bytes: &[u8]) -> Result<(), String> {
    let dir = target.parent().ok_or("no folder")?;
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let temp = dir.join(format!(".{name}.maestro-tmp"));
    std::fs::write(&temp, bytes).map_err(|e| e.to_string())?;
    std::fs::rename(&temp, target).map_err(|e| {
        let _ = std::fs::remove_file(&temp);
        e.to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locations_read_as_places() {
        let home = Path::new("/Users/me");
        assert_eq!(location_in("/Users/me/Documents/Work/Scans", Some(home)), "Documents › Work");
        assert_eq!(location_in("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Scans", Some(home)), "iCloud Drive");
        assert_eq!(location_in("/Users/me/Library/CloudStorage/OneDrive-Contoso/Scans", Some(home)), "OneDrive · Contoso");
        assert_eq!(location_in("/Users/me/Scans", Some(home)), "~");
        assert_eq!(location_in("/Volumes/X/Scans", Some(home)), "/Volumes/X");
    }

    #[test]
    fn stems_are_plain() {
        assert_eq!(file_stem_from_user(" report.PDF "), "report");
        assert_eq!(file_stem_from_user("a/b:c"), "a_b_c");
        assert_eq!(file_stem_from_user("NUL"), "_NUL");
    }
}
