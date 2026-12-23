//! Optimize PDF ▸ Advanced optimization as a job that reports its progress.
//!
//! Optimizing a large file takes a while (every image is decoded, resampled and re-encoded), so
//! it is split like OCR: [`Session::optimize_job`] captures a copy of the document and the
//! choices, and [`OptimizeJob::run`] works anywhere (the UI runs it on a worker thread),
//! reporting each [`OptimizeStage`] and stopping when asked to.

use std::sync::Arc;

use pdfcraft_cos::{SaveOptions, write_full};

use crate::{DocId, EditError, Hidden, OptimizeReport, Session, guard, optimize};

/// Where an optimization is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum OptimizeStage {
    /// Removing the user data chosen under Discard User Data.
    #[default]
    Discarding,
    /// Merging the fragments of a page picture into one image.
    Fragments,
    /// Removing fonts, images and other streams stored more than once.
    Deduplicating,
    /// Looking at page `done` (0-based) of `total` for a scan to split into layers.
    Scans { done: usize, total: usize },
    /// About to process image `done` (0-based) of `total`.
    Images { done: usize, total: usize },
    /// Discarding objects and compressing unencoded streams.
    CleaningUp,
    /// Merging identical fonts and images (with `dedupe_streams`).
    Merging,
    /// Writing the compressed copy.
    Writing,
}

impl OptimizeStage {
    /// How far along the whole run is, from 0 to 1. Images take most of the time; the rest are
    /// small fixed steps.
    pub fn fraction(self) -> f32 {
        match self {
            OptimizeStage::Discarding => 0.0,
            OptimizeStage::Fragments => 0.03,
            OptimizeStage::Deduplicating => 0.04,
            OptimizeStage::Scans { done, total } => 0.04 + 0.01 * if total == 0 { 1.0 } else { done.min(total) as f32 / total as f32 },
            OptimizeStage::Images { done, total } => 0.05 + 0.75 * if total == 0 { 1.0 } else { done.min(total) as f32 / total as f32 },
            OptimizeStage::CleaningUp => 0.8,
            OptimizeStage::Merging => 0.85,
            OptimizeStage::Writing => 0.9,
        }
    }
}

/// The optimized copy's bytes and what was done.
pub type Optimized = (Arc<Vec<u8>>, OptimizeReport);

/// What an optimization needs, independent of the session.
#[derive(Clone)]
pub struct OptimizeJob {
    cos: pdfcraft_cos::Document,
    settings: optimize::Settings,
    discard: Vec<Hidden>,
    opts: SaveOptions,
}

impl Session {
    /// Capture what optimizing document `id` with `settings` and the Remove Hidden Information
    /// `discard` categories needs. A full rewrite: signed documents are refused.
    pub fn optimize_job(&self, id: DocId, settings: &optimize::Settings, discard: &[Hidden]) -> Result<OptimizeJob, EditError> {
        let doc = self.get(id).ok_or(EditError::NoDocument)?;
        if doc.is_signed() {
            return Err(EditError::Signed);
        }
        let editor = doc.editor.as_ref().ok_or_else(|| EditError::ReadOnly(doc.read_only_reason.clone().unwrap_or_default()))?;
        Ok(OptimizeJob {
            cos: editor.cos.clone(),
            settings: settings.clone(),
            discard: discard.to_vec(),
            opts: SaveOptions {
                mod_date: self.now().map(pdfcraft_cos::pdf_date),
                object_streams: settings.effective_object_streams(),
                ..SaveOptions::default()
            },
        })
    }
}

impl OptimizeJob {
    /// Optimize and write the copy. `progress` is called as each stage starts and before each
    /// image; returning `false` stops with [`EditError::Cancelled`]. A panic is returned as an
    /// error, so a worker thread always reports back.
    pub fn run(self, mut progress: impl FnMut(OptimizeStage) -> bool) -> Result<Optimized, EditError> {
        guard(move || self.work(&mut progress)).map_err(EditError::Optimize)?
    }

    fn work(self, progress: &mut dyn FnMut(OptimizeStage) -> bool) -> Result<Optimized, EditError> {
        let OptimizeJob { mut cos, settings, discard, opts } = self;
        // Like every file written, without the values of Password-flag fields (#3926, #3944).
        pdfcraft_forms::clear_password_values(&mut cos).map_err(|e| EditError::Write(e.to_string()))?;
        pdfcraft_xfa::clear_password_values(&mut cos).map_err(|e| EditError::Write(e.to_string()))?;
        let mut step = |stage| if progress(stage) { Ok(()) } else { Err(EditError::Cancelled) };
        step(OptimizeStage::Discarding)?;
        let discarded = if discard.is_empty() {
            Vec::new()
        } else {
            // Every ticked category, as `remove_hidden` decides between them: with form fields
            // ticked, discarding hidden text also takes the hidden text the flattened appearances
            // bring onto the page, which no scan before flattening counts. It refuses when its scan
            // counts every one as 0, which would end the whole optimization, and may have changed
            // the copy by then (an empty outline root goes with bookmarks), so the copy from before
            // is kept instead: nothing is discarded.
            let before = cos.clone();
            match pdfcraft_redact::sanitize::remove_hidden(&mut cos, &discard) {
                Err(pdfcraft_redact::RedactError::NothingToApply) => {
                    cos = before;
                    Vec::new()
                }
                r => r?,
            }
        };
        let report = optimize::optimize_with_progress(&mut cos, &settings, &mut |s| {
            step(match s {
                optimize::Stage::Fragments => OptimizeStage::Fragments,
                optimize::Stage::Duplicates => OptimizeStage::Deduplicating,
                optimize::Stage::Scans { done, total } => OptimizeStage::Scans { done, total },
                optimize::Stage::Images { done, total } => OptimizeStage::Images { done, total },
                optimize::Stage::CleanUp => OptimizeStage::CleaningUp,
            })
            .is_ok()
        })
        .map_err(|e| match e {
            optimize::OptimizeError::Cancelled => EditError::Cancelled,
            e => EditError::Optimize(e.to_string()),
        })?;
        step(OptimizeStage::Merging)?;
        let all: Vec<pdfcraft_cos::ObjRef> = cos.object_numbers().into_iter().map(|n| pdfcraft_cos::ObjRef::new(n, cos.generation(n))).collect();
        // What the clean-up left identical (with `dedupe_streams`, which merged duplicates before
        // the images, counted with them).
        let merged = if settings.dedupe_streams {
            report.duplicates_removed + pdfcraft_organize::dedupe_resources(&mut cos, &all, false)
        } else {
            0
        };
        step(OptimizeStage::Writing)?;
        let bytes = write_full(&cos, &opts).map_err(|e| EditError::Write(e.to_string()))?;
        Ok((Arc::new(bytes), OptimizeReport { optimize: report, merged, discarded }))
    }
}

/// The settings of a target-size search at `level`, from 0 (the finest it tries: images to 300 ppi
/// above 450, JPEG quality 90) to 1 (the coarsest: 60 ppi, quality 15, black-and-white to 150 ppi),
/// the rest as in `base`. The resolution falls geometrically and the quality evenly, so each step
/// takes off about as much as the one before.
pub fn target_settings(base: &optimize::Settings, level: f64) -> optimize::Settings {
    let level = if level.is_finite() { level.clamp(0.0, 1.0) } else { 0.0 };
    let ppi = 300.0 * (60.0f64 / 300.0).powf(level);
    let quality = (90.0 - level * 75.0).round().clamp(1.0, 100.0) as u8;
    let images = optimize::ImageSettings { downsample: true, target_ppi: ppi, above_ppi: ppi * 1.5, compression: optimize::Compression::Jpeg(quality) };
    let mono_ppi = 300.0 - 150.0 * level;
    optimize::Settings {
        color: images,
        gray: images,
        mono: optimize::MonoSettings { downsample: true, target_ppi: mono_ppi, above_ppi: mono_ppi * 1.5, ..base.mono },
        dedupe_streams: true,
        mrc_scans: true,
        ..base.clone()
    }
}

/// Where a target-size search is: try `attempt` (0-based) of at most `attempts`, at `stage`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TargetStage {
    pub attempt: usize,
    pub attempts: usize,
    pub stage: OptimizeStage,
}

impl TargetStage {
    /// How far along the whole search is, from 0 to 1 (at most `attempts` tries).
    pub fn fraction(self) -> f32 {
        let attempts = self.attempts.max(1) as f32;
        ((self.attempt as f32 + self.stage.fraction()) / attempts).clamp(0.0, 1.0)
    }
}

/// What a target-size search found: whether a copy fits `budget` bytes, and the level, JPEG
/// quality and image resolution of the copy it returns (the finest that fits, or the coarsest it
/// tried when none does).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TargetSize {
    pub budget: u64,
    pub reached: bool,
    pub level: f64,
    pub quality: u8,
    pub ppi: f64,
    pub attempts: usize,
}

/// A target-size search, independent of the session (see [`Session::target_size_job`]).
pub struct TargetSizeJob {
    template: OptimizeJob,
    budget: u64,
    max_attempts: usize,
}

/// The most optimizations a target-size search runs: the finest, the coarsest, and a binary
/// search between them to within 1/32 of the range.
pub const TARGET_ATTEMPTS: usize = 7;

impl Session {
    /// Capture a search for the finest copy of document `id` that fits in `budget` bytes, from
    /// `base` (the other choices) and the `discard` categories. Like [`Session::optimize_job`],
    /// signed documents are refused.
    pub fn target_size_job(&self, id: DocId, base: &optimize::Settings, discard: &[Hidden], budget: u64) -> Result<TargetSizeJob, EditError> {
        Ok(TargetSizeJob { template: self.optimize_job(id, base, discard)?, budget, max_attempts: TARGET_ATTEMPTS })
    }

    /// The size the document would have optimized with `settings` and `discard`, quickly, for a
    /// before-and-after preview, and whether it is exact. A document of at most
    /// [`ESTIMATE_EXACT_BYTES`] or [`ESTIMATE_PAGES`] pages is optimized whole; a larger one by
    /// [`ESTIMATE_PAGES`] pages spread through it, optimized alone, their ratio applied to the
    /// whole file (fonts shared across pages make that an overestimate). Zopfli (`max_effort`) is
    /// left out, its usual 8 % taken off instead.
    pub fn estimate_optimized_size(&self, id: DocId, settings: &optimize::Settings, discard: &[Hidden]) -> Result<(u64, bool), EditError> {
        self.estimate_optimized_size_within(id, settings, discard, ESTIMATE_EXACT_BYTES)
    }

    /// [`Session::estimate_optimized_size`], optimizing documents of at most `exact_bytes` whole.
    pub fn estimate_optimized_size_within(&self, id: DocId, settings: &optimize::Settings, discard: &[Hidden], exact_bytes: u64) -> Result<(u64, bool), EditError> {
        let doc = self.get(id).ok_or(EditError::NoDocument)?;
        let total = doc.bytes.len() as u64;
        let quick = optimize::Settings { max_effort: false, ..settings.clone() };
        let job = self.optimize_job(id, &quick, discard)?;
        let pages = pdfcraft_annot::page_refs(&job.cos).map_err(|e| EditError::Optimize(e.to_string()))?.len();
        let zopfli = if settings.max_effort { 0.92 } else { 1.0 };
        if total <= exact_bytes || pages <= ESTIMATE_PAGES {
            let (bytes, _) = job.run(|_| true)?;
            return Ok(((bytes.len() as f64 * zopfli).round() as u64, !settings.max_effort));
        }
        // Pages spread through the document, the first and last among them.
        let picks: Vec<usize> = (0..ESTIMATE_PAGES).map(|k| k * (pages - 1) / (ESTIMATE_PAGES - 1)).collect();
        let mut combiner = pdfcraft_organize::Combiner::new();
        combiner.add("sample", &job.cos, Some(&picks)).map_err(EditError::from)?;
        let sample = combiner.finish().map_err(EditError::from)?;
        let before = write_full(&sample, &job.opts).map_err(|e| EditError::Write(e.to_string()))?.len() as f64;
        let (after, _) = OptimizeJob { cos: sample, ..job }.run(|_| true)?;
        let ratio = (after.len() as f64 / before.max(1.0)).min(1.0);
        Ok(((total as f64 * ratio * zopfli).round() as u64, false))
    }
}

/// The largest document [`Session::estimate_optimized_size`] optimizes whole.
pub const ESTIMATE_EXACT_BYTES: u64 = 32 << 20;

/// How many pages [`Session::estimate_optimized_size`] optimizes, at most.
pub const ESTIMATE_PAGES: usize = 8;

impl TargetSizeJob {
    /// At most this many optimizations (from 2).
    pub fn with_max_attempts(mut self, attempts: usize) -> Self {
        self.max_attempts = attempts.max(2);
        self
    }

    /// Search: the finest level first (kept if it fits), then the coarsest (returned, not reached,
    /// if even that doesn't fit), then a binary search between the last that didn't fit and the
    /// first that did, keeping the finest copy that fits. `progress` is called as each try's stages
    /// start; returning `false` stops with [`EditError::Cancelled`].
    pub fn run(self, mut progress: impl FnMut(TargetStage) -> bool) -> Result<(Optimized, TargetSize), EditError> {
        let TargetSizeJob { template, budget, max_attempts } = self;
        let base = template.settings.clone();
        let mut attempt = 0;
        let mut try_level = |level: f64, attempt: usize| -> Result<Optimized, EditError> {
            let job = OptimizeJob { settings: target_settings(&base, level), ..template.clone() };
            job.run(|stage| progress(TargetStage { attempt, attempts: max_attempts, stage }))
        };
        let outcome = |level: f64, reached: bool, attempts: usize| {
            let s = target_settings(&base, level);
            let quality = match s.color.compression {
                optimize::Compression::Jpeg(q) => q,
                _ => 0,
            };
            TargetSize { budget, reached, level, quality, ppi: s.color.target_ppi, attempts }
        };
        let finest = try_level(0.0, attempt)?;
        attempt += 1;
        if finest.0.len() as u64 <= budget {
            return Ok((finest, outcome(0.0, true, attempt)));
        }
        let coarsest = try_level(1.0, attempt)?;
        attempt += 1;
        if coarsest.0.len() as u64 > budget {
            return Ok((coarsest, outcome(1.0, false, attempt)));
        }
        let (mut low, mut high, mut best) = (0.0f64, 1.0f64, coarsest);
        while attempt < max_attempts {
            let mid = (low + high) / 2.0;
            let copy = try_level(mid, attempt)?;
            attempt += 1;
            if copy.0.len() as u64 <= budget {
                high = mid;
                best = copy;
            } else {
                low = mid;
            }
        }
        Ok((best, outcome(high, true, attempt)))
    }
}
