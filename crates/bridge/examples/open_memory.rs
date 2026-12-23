//! Opens a PDF the way the app does (`Engine::open_file`), renders its first page, and reports
//! the time taken and the process's resident memory. For measuring large files:
//!
//! ```sh
//! cargo run --release -p maestro-core --example open_memory -- big.pdf
//! /usr/bin/time -l target/release/examples/open_memory big.pdf   # peak RSS as well
//! ```
//!
//! Environment: `OPEN_MEMORY_OPEN_ONLY=1` stops after opening; `OPEN_MEMORY_RENDER_ALL=2,9`
//! renders every page at scale 2, nine times, and prints the times; `OPEN_MEMORY_SAVE_TO=path`
//! rotates the first page and saves there; `OPEN_MEMORY_PAUSE=secs` waits before exiting (for
//! `heap`/`vmmap`). Also the training run of Scripts/pgo-bridge.sh.

use std::io::Write;
use std::time::{Duration, Instant};

use maestro_core::{Engine, RenderJob};

/// Resident memory of this process in MB, read with `ps` (no `unsafe` libc call needed).
fn rss_mb() -> f64 {
    let pid = std::process::id().to_string();
    std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &pid])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.trim().parse::<f64>().ok())
        .map_or(0.0, |kb| kb / 1024.0)
}

/// Render `pages` at `scale` through the document's render pool and wait for all of them. A
/// new `tag` each call, so no earlier result counts.
fn render(engine: &Engine, document: u64, pages: &[u32], scale: f32) {
    static TAG: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let tag = TAG.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let jobs = pages
        .iter()
        .map(|&page| RenderJob { page, scale, tag, preview: false, tile_x: None, tile_y: None, tile_width: None, tile_height: None })
        .collect();
    if engine.request_renders(document, jobs).is_err() {
        return;
    }
    let mut left = pages.len();
    let deadline = Instant::now() + Duration::from_secs(600);
    while left > 0 && Instant::now() < deadline {
        match engine.take_rendered(document) {
            Ok(images) if !images.is_empty() => left = left.saturating_sub(images.iter().filter(|i| i.tag == tag).count()),
            Ok(_) => std::thread::sleep(Duration::from_millis(2)),
            Err(_) => return,
        }
    }
}

fn main() {
    let Some(path) = std::env::args().nth(1) else {
        let _ = writeln!(std::io::stderr(), "usage: open_memory <file.pdf>");
        std::process::exit(2);
    };
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "before open: {:.0} MB", rss_mb());
    let engine = Engine::new();
    let start = Instant::now();
    let summary = match engine.open_file(path, None) {
        Ok(s) => s,
        Err(e) => {
            let _ = writeln!(std::io::stderr(), "open failed: {e}");
            std::process::exit(1);
        }
    };
    let opened = start.elapsed();
    let _ = writeln!(out, "opened {} pages in {} ms: {:.0} MB", summary.pages.len(), opened.as_millis(), rss_mb());
    // OPEN_MEMORY_OPEN_ONLY=1: stop after opening (the peak RSS `time -l` reports is then open's).
    if std::env::var_os("OPEN_MEMORY_OPEN_ONLY").is_some() {
        return;
    }
    render(&engine, summary.id, &[0], 1.0);
    let _ = writeln!(out, "first page rendered at {} ms: {:.0} MB", start.elapsed().as_millis(), rss_mb());
    // OPEN_MEMORY_RENDER_ALL=<scale>[,<rounds>]: then render every page at that scale (2 is 144
    // dpi) through the app's render pool, `rounds` times (default 1), and report the times.
    if let Some(spec) = std::env::var("OPEN_MEMORY_RENDER_ALL").ok() {
        let mut parts = spec.split(',');
        let scale = parts.next().and_then(|s| s.parse::<f32>().ok()).unwrap_or(2.0);
        let rounds = parts.next().and_then(|s| s.parse::<usize>().ok()).unwrap_or(1);
        let pages: Vec<u32> = (0..u32::try_from(summary.pages.len()).unwrap_or(u32::MAX)).collect();
        let mut times = Vec::new();
        for _ in 0..rounds {
            let t = Instant::now();
            render(&engine, summary.id, &pages, scale);
            times.push(t.elapsed().as_millis());
        }
        let mut sorted = times.clone();
        sorted.sort_unstable();
        let median = sorted.get(sorted.len() / 2).copied().unwrap_or(0);
        let _ = writeln!(out, "rendered {} pages at scale {scale}, ms per round: {times:?}, median {median}", pages.len());
    }
    // OPEN_MEMORY_SAVE_TO=<path>: then rotate the first page and save there (an incremental save).
    if let Some(target) = std::env::var_os("OPEN_MEMORY_SAVE_TO").map(|p| p.to_string_lossy().into_owned()) {
        let t = Instant::now();
        if let Err(e) = engine.rotate_pages(summary.id, vec![0], 90) {
            let _ = writeln!(std::io::stderr(), "rotate failed: {e}");
        }
        let _ = writeln!(out, "rotated in {} ms: {:.0} MB", t.elapsed().as_millis(), rss_mb());
        let t = Instant::now();
        if let Err(e) = engine.save(summary.id, target) {
            let _ = writeln!(std::io::stderr(), "save failed: {e}");
        }
        let _ = writeln!(out, "saved in {} ms: {:.0} MB", t.elapsed().as_millis(), rss_mb());
    }
    // OPEN_MEMORY_PAUSE=<seconds>: stay alive so `heap`/`vmmap`/`malloc_history` can inspect it.
    if let Some(secs) = std::env::var("OPEN_MEMORY_PAUSE").ok().and_then(|s| s.parse::<u64>().ok()) {
        let _ = writeln!(out, "pid {} paused for {secs} s", std::process::id());
        let _ = out.flush();
        std::thread::sleep(Duration::from_secs(secs));
    }
    drop(engine);
}
