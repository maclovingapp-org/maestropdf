//! Opening, saving, closing and the undo history of documents.

use std::sync::Arc;

use pdfcraft_render::OpenError;

use crate::{BridgeError, Engine, doc};

/// Write `bytes` to `path` so that a full disk or a crash part-way never damages the file already
/// there: they go to a new file beside it, which then takes its place. A link is followed, so the
/// file it points to is the one replaced.
pub(crate) fn replace_file(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    let target = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    pdfcraft_platform::staging::write_atomically(&target, bytes, pdfcraft_platform::staging::StagingName::TagThenSuffix)
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct PageSummary {
    /// Displayed size in points, after `/Rotate` and `/UserUnit`.
    pub width: f32,
    pub height: f32,
    /// Page label, falling back to the 1-based page number.
    pub label: String,
    pub rotation: u16,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct DocumentSummary {
    pub id: u64,
    /// The file name shown in the tab.
    pub name: String,
    pub path: Option<String>,
    pub title: Option<String>,
    pub author: Option<String>,
    pub subject: Option<String>,
    pub keywords: Option<String>,
    pub creator: Option<String>,
    pub producer: Option<String>,
    pub pdf_version: String,
    pub file_size: u64,
    pub encrypted: bool,
    pub tagged: bool,
    pub has_javascript: bool,
    pub pages: Vec<PageSummary>,
    pub annotation_count: u32,
    pub form_field_count: u32,
    pub layer_count: u32,
    pub dirty: bool,
    pub read_only_reason: Option<String>,
    pub undo_label: Option<String>,
    pub redo_label: Option<String>,
    /// How many steps Undo can take back: it grows by one with each edit, so the app can tell an
    /// edit just happened (Undo on its toast) and list what changed since the last save.
    pub undo_depth: u32,
}

pub(crate) fn open_error(e: OpenError) -> BridgeError {
    match e {
        OpenError::NeedsPassword => BridgeError::PasswordRequired,
        OpenError::WrongPassword => BridgeError::WrongPassword,
        other => BridgeError::Open { message: other.to_string() },
    }
}

impl Engine {
    pub(crate) fn summary_of(&self, id: u64) -> Result<DocumentSummary, BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(id)).ok_or(BridgeError::NoDocument)?;
        let info = &d.info;
        Ok(DocumentSummary {
            id,
            name: d.name.clone(),
            path: d.path.clone(),
            title: info.title.clone(),
            author: info.author.clone(),
            subject: info.subject.clone(),
            keywords: info.keywords.clone(),
            creator: info.creator.clone(),
            producer: info.producer.clone(),
            pdf_version: info.pdf_version.clone(),
            file_size: u64::try_from(info.file_size).unwrap_or(u64::MAX),
            encrypted: info.encrypted,
            tagged: info.tagged,
            has_javascript: info.has_javascript,
            pages: info
                .pages
                .iter()
                .map(|p| PageSummary { width: p.width, height: p.height, label: p.label.clone(), rotation: p.rotation })
                .collect(),
            annotation_count: u32::try_from(info.annotations.len()).unwrap_or(u32::MAX),
            form_field_count: u32::try_from(d.form.len()).unwrap_or(u32::MAX),
            layer_count: u32::try_from(info.layers.len()).unwrap_or(u32::MAX),
            dirty: d.dirty,
            read_only_reason: d.read_only_reason.clone(),
            undo_label: d.can_undo().map(str::to_owned),
            redo_label: d.can_redo().map(str::to_owned),
            undo_depth: u32::try_from(d.undo_depth()).unwrap_or(u32::MAX),
        })
    }
}

#[uniffi::export]
impl Engine {
    /// Open a PDF (or a file the engine converts, such as an image) from disk.
    pub fn open_file(&self, path: String, password: Option<String>) -> Result<DocumentSummary, BridgeError> {
        let bytes = std::fs::read(&path).map_err(|e| BridgeError::Io { message: e.to_string() })?;
        let name = std::path::Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.clone());
        // Reading a long file takes a second or more. Only the step that adds it to the session
        // holds the lock, so calls about the other documents don't wait.
        let context = self.lock()?.open_context();
        let prepared = context.prepare_open(name, Some(path), Arc::new(bytes), password.as_deref()).map_err(open_error)?;
        let id = self.lock()?.commit_open(prepared);
        self.summary_of(id.0)
    }

    /// Open PDF bytes that have no file yet (a new or combined document).
    pub fn open_bytes(&self, name: String, bytes: Vec<u8>) -> Result<DocumentSummary, BridgeError> {
        let id = {
            let mut session = self.lock()?;
            session.open_new(name, Arc::new(bytes)).map_err(open_error)?
        };
        self.summary_of(id.0)
    }

    pub fn summary(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.summary_of(document)
    }

    pub fn close(&self, document: u64) -> Result<(), BridgeError> {
        self.lock()?.close(doc(document));
        crate::areas::forget_text((self.serial, document));
        Ok(())
    }

    /// The document as it is now (unsaved changes included), without saving it: for sharing.
    pub fn document_bytes(&self, document: u64) -> Result<Vec<u8>, BridgeError> {
        let session = self.lock()?;
        let bytes = session.save_bytes(doc(document))?;
        // A save written just now is ours alone: hand it over rather than copying it (on a large
        // file that copy is the size of the file).
        Ok(Arc::try_unwrap(bytes).unwrap_or_else(|shared| shared.as_slice().to_vec()))
    }

    /// Write the document to `path` (an incremental save of the working file) and mark it saved.
    /// `Session::save_to` lets go of the working copy while the save is written, so an edited
    /// large file peaks at two copies in memory rather than three.
    pub fn save(&self, document: u64, path: String) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.save_to(doc(document), Some(path.clone()), |bytes| {
            replace_file(std::path::Path::new(&path), bytes).map_err(|e| BridgeError::Io { message: e.to_string() })
        })?;
        self.summary_of(document)
    }

    /// The document's file was renamed or moved to `path` (the app moved it): later saves go
    /// there and the tab shows the new name. Nothing is written.
    pub fn relocate(&self, document: u64, path: String) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.relocate(doc(document), path)?;
        self.summary_of(document)
    }

    pub fn undo(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.undo(doc(document))?;
        self.summary_of(document)
    }

    pub fn redo(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.redo(doc(document))?;
        self.summary_of(document)
    }

    pub fn revert(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.revert(doc(document))?;
        self.summary_of(document)
    }
}
