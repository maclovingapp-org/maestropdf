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
}

#[uniffi::export]
impl Engine {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self { session: Mutex::new(Session::new()) })
    }
}

impl Engine {
    pub(crate) fn lock(&self) -> Result<MutexGuard<'_, Session>, BridgeError> {
        self.session.lock().map_err(|_| BridgeError::Internal)
    }
}

pub(crate) fn doc(id: u64) -> DocId {
    DocId(id)
}
