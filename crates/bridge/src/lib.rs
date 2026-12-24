//! maestro-core: the API the Maestro PDF app (Swift) uses to reach the upstream engine.
//!
//! Everything crossing the boundary is an owned snapshot (records, byte buffers) or the
//! [`Engine`] handle; nothing borrows engine state across calls. Feature areas add their own
//! module with `#[uniffi::export] impl Engine { … }` blocks and records, so the surface grows
//! area by area without touching the others.

#![deny(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unimplemented, clippy::todo, clippy::unreachable)]

use std::sync::{Arc, Mutex, MutexGuard};

use pdfcraft_engine::{DocId, Session};

mod areas;
mod catalog;
mod document;
mod platform_ocr;
mod shortcuts;
mod render;

pub use catalog::*;
pub use document::*;
pub use render::*;

uniffi::setup_scaffolding!();

/// Why a call failed. `message` is English, ready to show.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum BridgeError {
    #[error("{message}")]
    Open { message: String },
    #[error("This document needs a password.")]
    PasswordRequired,
    #[error("The password is not correct.")]
    WrongPassword,
    #[error("{message}")]
    Edit { message: String },
    #[error("{message}")]
    Io { message: String },
    #[error("That document is no longer open.")]
    NoDocument,
    #[error("The engine stopped responding.")]
    Internal,
}

impl From<pdfcraft_engine::EditError> for BridgeError {
    fn from(e: pdfcraft_engine::EditError) -> Self {
        Self::Edit { message: e.to_string() }
    }
}

/// The open documents and everything done to them. One per app.
#[derive(uniffi::Object)]
pub struct Engine {
    session: Mutex<Session>,
    /// Tells engines apart in the caches they share: every engine numbers its documents from 1.
    serial: u64,
}

#[uniffi::export]
impl Engine {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        static SERIAL: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        Arc::new(Self { session: Mutex::new(Session::new()), serial: SERIAL.fetch_add(1, std::sync::atomic::Ordering::Relaxed) })
    }
}

impl Engine {
    pub(crate) fn lock(&self) -> Result<MutexGuard<'_, Session>, BridgeError> {
        // A panic in one call (the engine's guards catch most) poisons the lock. Refusing every
        // later call would take the unsaved changes of all open documents with it, so carry on:
        // an edit replaces the document's state only once it has succeeded.
        Ok(self.session.lock().unwrap_or_else(std::sync::PoisonError::into_inner))
    }
}

pub(crate) fn doc(id: u64) -> DocId {
    DocId(id)
}
