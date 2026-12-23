//! Builds `Fixtures/showcase.pdf`, the Maestro PDF showcase document.
//!
//! Ported from PdfCraft's `cargo xtask demo-pdf` (see Docs/UPSTREAM.md). Run it with
//! `cargo run -p showcase-pdf --release`; it needs Google Chrome or Chromium.

use std::process::ExitCode;

mod assets;
mod demo_pdf;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match demo_pdf::run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("showcase-pdf: {e:#}");
            ExitCode::FAILURE
        }
    }
}
