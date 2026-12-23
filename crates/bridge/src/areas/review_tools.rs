//! Measure, compare, accessibility, actions, stamps, tags, JavaScript.
//!
//! Page coordinates cross the boundary as *view points*: the displayed page in PDF points,
//! origin top-left, y down, after `/Rotate` and `/UserUnit` (what `PageContext` lays out). The
//! engine's PDF user space stays on this side.

use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex};

use pdfcraft_engine::a11y::{self, Category, Rule, Status, TagInfo, TagPlacement, TagProperty};
use pdfcraft_engine::measure::{self, Kind, PageUnit, Scale};
use pdfcraft_engine::{Document, Edit, MarkFile, NewAnnotation, Session, Shape, StampGroup, StampKind, Style};

use crate::{BridgeError, DocumentSummary, Engine, doc};

fn edit_error(message: impl Into<String>) -> BridgeError {
    BridgeError::Edit { message: message.into() }
}

fn index(v: u32) -> usize {
    usize::try_from(v).unwrap_or(usize::MAX)
}

fn small(v: usize) -> u32 {
    u32::try_from(v).unwrap_or(u32::MAX)
}

// MARK: - Shared records

/// A point on the displayed page (view points: origin top-left, y down).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct DisplayPoint {
    pub x: f64,
    pub y: f64,
}

/// A rectangle on the displayed page (view points: origin top-left, y down).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct DisplayRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

fn to_user(d: &Document, page: usize, p: DisplayPoint) -> Result<measure::Point, BridgeError> {
    d.measurement_to_user(page, [p.x, p.y]).map_err(edit_error)
}

fn to_view(d: &Document, page: usize, p: measure::Point) -> Option<DisplayPoint> {
    d.measurement_to_view(page, p).ok().map(|[x, y]| DisplayPoint { x, y })
}

/// A user-space box [x0, y0, x1, y1] on `page` as a view rectangle (all four corners, so a rotated
/// page still gets its bounding box).
fn rect_to_view(d: &Document, page: usize, r: [f64; 4]) -> Option<DisplayRect> {
    let corners = [[r[0], r[1]], [r[2], r[1]], [r[0], r[3]], [r[2], r[3]]];
    let mut xs = Vec::with_capacity(4);
    let mut ys = Vec::with_capacity(4);
    for c in corners {
        let v = to_view(d, page, c)?;
        xs.push(v.x);
        ys.push(v.y);
    }
    let (x0, x1) = (xs.iter().copied().fold(f64::INFINITY, f64::min), xs.iter().copied().fold(f64::NEG_INFINITY, f64::max));
    let (y0, y1) = (ys.iter().copied().fold(f64::INFINITY, f64::min), ys.iter().copied().fold(f64::NEG_INFINITY, f64::max));
    (x0.is_finite() && y0.is_finite() && x1.is_finite() && y1.is_finite()).then_some(DisplayRect { x: x0, y: y0, width: x1 - x0, height: y1 - y0 })
}

/// Pages Compare (and other fields) accept: "1-3, 5" as 0-based pages, sorted and unique. Blank
/// means every page (an empty list).
#[uniffi::export]
pub fn review_parse_page_selection(text: String, count: u32) -> Result<Vec<u32>, BridgeError> {
    let count = index(count);
    if text.len() > 16_384 {
        return Err(edit_error(format!("{:?} is not a page number or label", text.chars().take(80).collect::<String>())));
    }
    if text.trim().is_empty() {
        return Ok(Vec::new());
    }
    let mut pages = BTreeSet::new();
    let mut budget = 1_000_000usize;
    let number = |token: &str| -> Result<usize, BridgeError> {
        let t = token.trim();
        let n = if !t.is_empty() && t.bytes().all(|b| b.is_ascii_digit()) { t.parse::<usize>().ok() } else { None }
            .ok_or_else(|| edit_error(format!("{token:?} is not a page number or label")))?;
        if n == 0 || n > count { Err(edit_error(format!("page {n} is out of range (1–{count})"))) } else { Ok(n - 1) }
    };
    for part in text.split([',', ';']).map(str::trim) {
        let (a, b) = match part.split_once('-') {
            Some((a, b)) => (number(a)?, number(b)?),
            None => {
                let p = number(part)?;
                (p, p)
            }
        };
        let (a, b) = (a.min(b), a.max(b));
        let size = b.saturating_sub(a).saturating_add(1);
        budget = budget.checked_sub(size).ok_or_else(|| edit_error(format!("{part:?} is not a page number or label")))?;
        pages.extend(a..=b);
    }
    Ok(pages.into_iter().map(small).collect())
}

// MARK: - Measure

/// A drawing scale (ISO 32000-2 §12.9 rectilinear measure), as the engine reads it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasureScale {
    pub x: f64,
    pub y: f64,
    pub unit: String,
    pub distance_factor: f64,
    pub area_factor: f64,
    pub area_unit: String,
    pub precision: u8,
    /// "1 mm = 50 mm", shown under the reading.
    pub ratio: String,
}

impl From<Scale> for MeasureScale {
    fn from(s: Scale) -> Self {
        Self {
            x: s.x,
            y: s.y,
            unit: s.unit,
            distance_factor: s.distance_factor,
            area_factor: s.area_factor,
            area_unit: s.area_unit,
            precision: s.precision,
            ratio: s.ratio,
        }
    }
}

impl From<MeasureScale> for Scale {
    fn from(s: MeasureScale) -> Self {
        Scale {
            x: s.x,
            y: s.y,
            unit: s.unit,
            distance_factor: s.distance_factor,
            area_factor: s.area_factor,
            area_unit: s.area_unit,
            precision: s.precision,
            ratio: s.ratio,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MeasureKind {
    Distance,
    Perimeter,
    Area,
}

impl From<MeasureKind> for Kind {
    fn from(k: MeasureKind) -> Self {
        match k {
            MeasureKind::Distance => Kind::Distance,
            MeasureKind::Perimeter => Kind::Perimeter,
            MeasureKind::Area => Kind::Area,
        }
    }
}

impl From<Kind> for MeasureKind {
    fn from(k: Kind) -> Self {
        match k {
            Kind::Distance => MeasureKind::Distance,
            Kind::Perimeter => MeasureKind::Perimeter,
            Kind::Area => MeasureKind::Area,
        }
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasureReading {
    pub kind: MeasureKind,
    pub value: f64,
    pub unit: String,
    /// "12.34 in".
    pub label: String,
    pub delta_x: f64,
    pub delta_y: f64,
    pub angle: f64,
}

impl From<measure::Reading> for MeasureReading {
    fn from(r: measure::Reading) -> Self {
        Self { kind: r.kind.into(), value: r.value, unit: r.unit, label: r.label, delta_x: r.delta_x, delta_y: r.delta_y, angle: r.angle }
    }
}

/// Which drawn geometry the pointer snaps to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MeasureSnapOptions {
    pub endpoints: bool,
    pub midpoints: bool,
    pub intersections: bool,
    pub paths: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MeasureSnapKind {
    Endpoint,
    Midpoint,
    Intersection,
    Path,
}

/// Where a pointer lands once snapped (and Shift-constrained), with what it snapped to and why
/// snapping was limited, if it was.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasureSnap {
    pub point: DisplayPoint,
    pub kind: Option<MeasureSnapKind>,
    pub warning: Option<String>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasurementInfo {
    pub page: u32,
    /// The annotation's index on its page.
    pub index: u32,
    pub label: String,
    pub reading: MeasureReading,
    pub scale: MeasureScale,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct UnsupportedMeasurement {
    pub page: u32,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasurementListing {
    pub measurements: Vec<MeasurementInfo>,
    pub unsupported: Vec<UnsupportedMeasurement>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasurementCsv {
    pub csv: String,
    /// Measurements in a format the engine can't read, left out of the file.
    pub unsupported: u32,
}

/// The fields a page's scale seeds the panel with: one page unit and what it measures.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasureSeed {
    pub real_distance: f64,
    pub unit: String,
    pub precision: u8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum MeasurePageUnit {
    Pt,
    In,
    Mm,
    Cm,
}

impl From<MeasurePageUnit> for PageUnit {
    fn from(u: MeasurePageUnit) -> Self {
        match u {
            MeasurePageUnit::Pt => PageUnit::Pt,
            MeasurePageUnit::In => PageUnit::In,
            MeasurePageUnit::Mm => PageUnit::Mm,
            MeasurePageUnit::Cm => PageUnit::Cm,
        }
    }
}

/// Apply scale: the panel's drawing-scale fields and where the viewport is.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct MeasureScaleRequest {
    pub page: u32,
    /// The page side, in `page_unit`.
    pub drawing: f64,
    pub page_unit: MeasurePageUnit,
    pub real_distance: f64,
    pub unit: String,
    pub precision: u8,
    /// The whole page, or `rect` (view points).
    pub whole_page: bool,
    pub rect: DisplayRect,
    pub name: String,
}

/// The snapping geometry of the last page asked for, per edit generation: extraction is not
/// repeated on every pointer move.
type GeometryCache = Option<(u64, usize, u64, Arc<Result<measure::snap::Geometry, String>>)>;
static GEOMETRY: Mutex<GeometryCache> = Mutex::new(None);

fn geometry(d: &Document, id: u64, page: usize) -> Arc<Result<measure::snap::Geometry, String>> {
    let generation = d.edit_generation();
    if let Ok(cache) = GEOMETRY.lock()
        && let Some((cid, cpage, cgen, g)) = cache.as_ref()
        && *cid == id
        && *cpage == page
        && *cgen == generation
    {
        return g.clone();
    }
    let g = Arc::new(d.measurement_paths(page));
    if let Ok(mut cache) = GEOMETRY.lock() {
        *cache = Some((id, page, generation, g.clone()));
    }
    g
}

#[uniffi::export]
impl Engine {
    /// The scale that measures from `at` on `page`: the page's viewport there, else true size in
    /// `unit` (`per_point` of them in one PDF point).
    pub fn measure_scale_at(&self, document: u64, page: u32, at: DisplayPoint, per_point: f64, unit: String) -> Result<MeasureScale, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let p = index(page);
        let user = to_user(d, p, at)?;
        d.measurement_scale_or(p, user, per_point, &unit).map(Into::into).map_err(edit_error)
    }

    /// The live reading of `points` (view points on `page`) measured with `scale`.
    pub fn measure_reading(
        &self,
        document: u64,
        page: u32,
        kind: MeasureKind,
        points: Vec<DisplayPoint>,
        scale: MeasureScale,
    ) -> Result<MeasureReading, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let p = index(page);
        let user = points.into_iter().map(|v| to_user(d, p, v)).collect::<Result<Vec<_>, _>>()?;
        measure::reading(kind.into(), &user, &scale.into()).map(Into::into).map_err(|e| edit_error(e.to_string()))
    }

    /// Snap a pointer at `at` to the page's drawing (when `snap` is set) and constrain it to 45°
    /// steps from `last` (Shift). `tolerance` is in view points (sensitivity / zoom).
    pub fn measure_snap(
        &self,
        document: u64,
        page: u32,
        at: DisplayPoint,
        tolerance: f64,
        snap: Option<MeasureSnapOptions>,
        last: Option<DisplayPoint>,
    ) -> Result<MeasureSnap, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let p = index(page);
        let mut point = to_user(d, p, at)?;
        let mut kind = None;
        let mut warning = None;
        if let Some(options) = snap {
            let g = geometry(d, document, p);
            match g.as_ref() {
                Err(e) => warning = Some(e.clone()),
                Ok(paths) => {
                    if paths.truncated {
                        warning = Some("This drawing exceeds the snapping limit; only the first paths are used.".into());
                    } else if paths.unreadable > 0 {
                        warning = Some("Some page content couldn't be read; snapping uses the rest.".into());
                    }
                    let tol = to_user(d, p, DisplayPoint { x: at.x + tolerance, y: at.y }).map(|q| measure::distance(point, q)).unwrap_or(tolerance);
                    let options = measure::snap::SnapOptions {
                        endpoints: options.endpoints,
                        midpoints: options.midpoints,
                        intersections: options.intersections,
                        paths: options.paths,
                    };
                    if options.intersections && paths.intersection_limited(point, tol) {
                        warning = Some("This area has too many overlapping paths; intersection snapping is limited.".into());
                    }
                    if let Ok(Some(hit)) = paths.snap(point, tol, options) {
                        point = hit.point;
                        kind = Some(match hit.kind {
                            measure::snap::SnapKind::Endpoint => MeasureSnapKind::Endpoint,
                            measure::snap::SnapKind::Midpoint => MeasureSnapKind::Midpoint,
                            measure::snap::SnapKind::Intersection => MeasureSnapKind::Intersection,
                            measure::snap::SnapKind::Path => MeasureSnapKind::Path,
                        });
                    }
                }
            }
        }
        if let Some(last) = last {
            let last = to_user(d, p, last)?;
            point = measure::snap::constrain(last, point);
        }
        let point = to_view(d, p, point).unwrap_or(at);
        Ok(MeasureSnap { point, kind, warning })
    }

    /// Seed the drawing-scale fields from the scale at the page's origin.
    pub fn measure_seed(&self, document: u64, page: u32, per_point: f64, unit: String, display_unit: String) -> Result<MeasureSeed, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let p = index(page);
        let a = d.measurement_to_user(p, [0.0, 0.0]).map_err(edit_error)?;
        let scale = d.measurement_scale_or(p, a, per_point, &unit).map_err(edit_error)?;
        let page_unit = PageUnit::from_label(&scale.unit).or_else(|| PageUnit::from_label(&display_unit)).unwrap_or(PageUnit::Pt);
        let b = d.measurement_to_user(p, [page_unit.points(), 0.0]).map_err(edit_error)?;
        let reading = measure::reading(Kind::Distance, &[a, b], &scale).map_err(|e| edit_error(e.to_string()))?;
        Ok(MeasureSeed { real_distance: reading.value, unit: scale.unit, precision: scale.precision })
    }

    /// Save a measurement (a line, polyline or polygon annotation with a /Measure dictionary).
    #[allow(clippy::too_many_arguments)]
    pub fn measure_add(
        &self,
        document: u64,
        page: u32,
        kind: MeasureKind,
        points: Vec<DisplayPoint>,
        scale: MeasureScale,
        label: String,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let p = index(page);
            let user = {
                let d = document_of(&session, document)?;
                points.into_iter().map(|v| to_user(d, p, v)).collect::<Result<Vec<_>, _>>()?
            };
            let minimum = if kind == MeasureKind::Area { 3 } else { 2 };
            if user.len() < minimum {
                return Err(edit_error(format!("This measurement needs at least {minimum} points.")));
            }
            let edit = Edit::AddMeasurement(measure::NewMeasurement {
                page: p,
                kind: kind.into(),
                points: user,
                scale: scale.into(),
                style: Style { color: [0.0, 0.47, 0.84], ..Style::default() },
                label,
                author,
            });
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }

    /// Apply scale: store a drawing scale for the page (or a viewport rectangle of it).
    pub fn measure_set_scale(&self, document: u64, request: MeasureScaleRequest) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let p = index(request.page);
            let edit = {
                let d = document_of(&session, document)?;
                if !d.allows_annotation() {
                    return Err(edit_error("This document doesn't allow comments."));
                }
                let info = d.info.pages.get(p).ok_or_else(|| edit_error("The page no longer exists."))?;
                let a = d.measurement_to_user(p, [0.0, 0.0]).map_err(edit_error)?;
                let b = d.measurement_to_user(p, [1.0, 0.0]).map_err(edit_error)?;
                let scale = Scale::ratio(a, b, request.drawing, request.page_unit.into(), request.real_distance, &request.unit, request.precision)
                    .map_err(|e| edit_error(e.to_string()))?;
                let r = if request.whole_page {
                    DisplayRect { x: 0.0, y: 0.0, width: f64::from(info.width), height: f64::from(info.height) }
                } else {
                    request.rect
                };
                let u = to_user(d, p, DisplayPoint { x: r.x, y: r.y })?;
                let v = to_user(d, p, DisplayPoint { x: r.x + r.width, y: r.y + r.height })?;
                Edit::SetMeasurementScale {
                    page: p,
                    bbox: [u[0].min(v[0]), u[1].min(v[1]), u[0].max(v[0]), u[1].max(v[1])],
                    name: request.name,
                    scale,
                }
            };
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }

    /// Saved measurements and the ones in a format that can't be read.
    pub fn measurements(&self, document: u64) -> Result<MeasurementListing, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let listing = d.measurements().map_err(edit_error)?;
        Ok(MeasurementListing {
            measurements: listing
                .measurements
                .into_iter()
                .map(|m| MeasurementInfo {
                    page: small(m.page),
                    index: small(m.index),
                    label: m.label,
                    reading: m.reading.into(),
                    scale: m.scale.into(),
                })
                .collect(),
            unsupported: listing.unsupported.into_iter().map(|u| UnsupportedMeasurement { page: small(u.page), reason: u.reason }).collect(),
        })
    }

    /// Export measurements as CSV.
    pub fn measurements_csv(&self, document: u64) -> Result<MeasurementCsv, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let listing = d.measurements().map_err(edit_error)?;
        Ok(MeasurementCsv { csv: measure::csv(&listing.measurements), unsupported: small(listing.unsupported.len()) })
    }

    /// Whether the document allows adding comments (measurements, stamps).
    pub fn measure_allowed(&self, document: u64) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        Ok(document_of(&session, document)?.allows_annotation())
    }
}

fn document_of(session: &Session, id: u64) -> Result<&Document, BridgeError> {
    session.get(doc(id)).ok_or(BridgeError::NoDocument)
}

// MARK: - Stamps

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum StampSection {
    Dynamic,
    SignHere,
    StandardBusiness,
}

/// A built-in stamp of the palette.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct StampInfo {
    /// The stamp's `/Name` (stable id).
    pub id: String,
    /// The text on the stamp.
    pub label: String,
    pub section: StampSection,
    pub red: f32,
    pub green: f32,
    pub blue: f32,
    /// Size when placed with a click, in points.
    pub width: f64,
    pub height: f64,
}

/// The palette's stamps: Dynamic, Sign Here, Standard Business, in palette order.
#[uniffi::export]
pub fn stamp_kinds() -> Vec<StampInfo> {
    StampKind::ALL
        .into_iter()
        .map(|k| {
            let [r, g, b] = k.color();
            let (width, height) = k.size();
            StampInfo {
                id: k.name().to_owned(),
                label: k.label().to_owned(),
                section: match k.group() {
                    StampGroup::Dynamic => StampSection::Dynamic,
                    StampGroup::SignHere => StampSection::SignHere,
                    StampGroup::StandardBusiness => StampSection::StandardBusiness,
                },
                red: r as f32,
                green: g as f32,
                blue: b as f32,
                width,
                height,
            }
        })
        .collect()
}

/// A custom stamp from the user's library.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CustomStampFile {
    pub name: String,
    /// The source file's name (its extension tells images from PDFs).
    pub file: String,
    /// The page of a PDF (0-based).
    pub page: u32,
    pub bytes: Vec<u8>,
}

/// Stamp files larger than this aren't kept in the library.
#[uniffi::export]
pub fn max_stamp_bytes() -> u64 {
    4 << 20
}

#[uniffi::export]
impl Engine {
    /// Place stamp `id` centred on `center` (view points), upright as the page is shown. Dynamic
    /// stamps get a "By … at …" line.
    pub fn place_stamp(&self, document: u64, page: u32, id: String, center: DisplayPoint, author: String) -> Result<DocumentSummary, BridgeError> {
        let kind = StampKind::from_name(id.as_bytes()).ok_or_else(|| edit_error(format!("There is no stamp named {id}.")))?;
        {
            let mut session = self.lock()?;
            let p = index(page);
            let edit = {
                let d = document_of(&session, document)?;
                if !d.allows_annotation() {
                    return Err(edit_error("This document doesn't allow comments."));
                }
                let (w, h) = kind.size();
                let a = to_user(d, p, DisplayPoint { x: center.x - w / 2.0, y: center.y - h / 2.0 })?;
                let b = to_user(d, p, DisplayPoint { x: center.x + w / 2.0, y: center.y + h / 2.0 })?;
                let rect = [a[0].min(b[0]), a[1].min(b[1]), a[0].max(b[0]), a[1].max(b[1])];
                let by = (kind.group() == StampGroup::Dynamic).then(|| session.stamp_by_line(&author));
                let shape = Shape::Stamp { rect, stamp: kind, by };
                Edit::AddAnnotation(NewAnnotation { page: p, style: Style::default_for(&shape), shape, contents: String::new(), author })
            };
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }

    /// Place a custom stamp at `at` (view points), at its natural size.
    pub fn place_custom_stamp(
        &self,
        document: u64,
        page: u32,
        stamp: CustomStampFile,
        at: DisplayPoint,
        author: String,
    ) -> Result<DocumentSummary, BridgeError> {
        if stamp.bytes.len() as u64 > max_stamp_bytes() {
            return Err(edit_error(format!("{} is too large for a stamp (at most 4 MB)", stamp.file)));
        }
        {
            let mut session = self.lock()?;
            let p = index(page);
            let u = to_user(document_of(&session, document)?, p, at)?;
            let edit = Edit::AddCustomStamp {
                page: p,
                rect: [u[0], u[1], u[0], u[1]],
                name: stamp.name,
                file: MarkFile { name: stamp.file, bytes: Arc::new(stamp.bytes), page: index(stamp.page) },
                author,
            };
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }
}

// MARK: - Tags

/// A reachable indirect structure tag.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TagRecord {
    pub num: u32,
    pub generation: u16,
    pub parent_num: Option<u32>,
    pub parent_generation: Option<u16>,
    pub depth: u32,
    pub kind: String,
    pub title: Option<String>,
    pub actual_text: Option<String>,
    pub alt: Option<String>,
    pub language: Option<String>,
    pub page: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TagContentRecord {
    pub page: Option<u32>,
    pub mcid: i64,
    pub text: String,
}

/// The editable properties of a tag (empty: none).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TagDraft {
    pub kind: String,
    pub title: String,
    pub actual_text: String,
    pub alt: String,
    pub language: String,
}

fn find_tag(tags: &[TagInfo], num: u32, generation: u16) -> Result<&TagInfo, BridgeError> {
    tags.iter().find(|t| t.object.num == num && t.object.generation == generation).ok_or_else(|| edit_error("That tag is no longer in the document."))
}

/// The edit that turns `tag` into `draft`: nothing when nothing changed, one property, or a batch.
fn tag_edit(tag: &TagInfo, draft: &TagDraft) -> Option<Edit> {
    let mut edits = Vec::new();
    let mut add = |property, prior: Option<&str>, next: &str| {
        let value = (!next.is_empty()).then(|| next.to_owned());
        if prior != value.as_deref() {
            edits.push(Edit::SetTagProperty { object: tag.object, property, value });
        }
    };
    add(TagProperty::Type, Some(&tag.kind), &draft.kind);
    add(TagProperty::Title, tag.title.as_deref(), &draft.title);
    add(TagProperty::ActualText, tag.actual_text.as_deref(), &draft.actual_text);
    add(TagProperty::AlternateText, tag.alt.as_deref(), &draft.alt);
    add(TagProperty::Language, tag.language.as_deref(), &draft.language);
    match edits.len() {
        0 => None,
        1 => edits.pop(),
        _ => Some(Edit::Batch { label: "Change tag properties".into(), edits }),
    }
}

#[uniffi::export]
impl Engine {
    /// The document's editable structure tags, in document order.
    pub fn tags(&self, document: u64) -> Result<Vec<TagRecord>, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        Ok(d.tags()
            .into_iter()
            .map(|t| TagRecord {
                num: t.object.num,
                generation: t.object.generation,
                parent_num: t.parent.map(|p| p.num),
                parent_generation: t.parent.map(|p| p.generation),
                depth: small(t.depth),
                kind: t.kind,
                title: t.title,
                actual_text: t.actual_text,
                alt: t.alt,
                language: t.language,
                page: t.page.map(small),
            })
            .collect())
    }

    /// The marked content a tag owns directly.
    pub fn tag_content(&self, document: u64, num: u32, generation: u16) -> Result<Vec<TagContentRecord>, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let tags = d.tags();
        let tag = find_tag(&tags, num, generation)?;
        let items = d.tag_content(tag.object).map_err(|e| edit_error(e.to_string()))?;
        Ok(items.into_iter().map(|i| TagContentRecord { page: i.page.map(small), mcid: i.mcid, text: i.text }).collect())
    }

    /// Whether the document may be changed (the Tags panel's fields are enabled).
    pub fn tags_editable(&self, document: u64) -> Result<bool, BridgeError> {
        let session = self.lock()?;
        Ok(document_of(&session, document)?.allows_modification())
    }

    /// Save tag properties: one undo step for every property that changed.
    pub fn set_tag_properties(&self, document: u64, num: u32, generation: u16, draft: TagDraft) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let edit = {
                let tags = document_of(&session, document)?.tags();
                let tag = find_tag(&tags, num, generation)?;
                tag_edit(tag, &draft)
            };
            if let Some(edit) = edit {
                session.apply(doc(document), edit)?;
            }
        }
        self.summary_of(document)
    }

    /// Move a tag before (`before`) or after a sibling.
    pub fn move_tag(
        &self,
        document: u64,
        num: u32,
        generation: u16,
        anchor_num: u32,
        anchor_generation: u16,
        before: bool,
    ) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let edit = {
                let tags = document_of(&session, document)?.tags();
                let tag = find_tag(&tags, num, generation)?;
                let anchor = find_tag(&tags, anchor_num, anchor_generation)?;
                Edit::MoveTag {
                    object: tag.object,
                    anchor: anchor.object,
                    placement: if before { TagPlacement::Before } else { TagPlacement::After },
                }
            };
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }

    /// Mark as artifact: retire a leaf tag and mark its content as an artifact.
    pub fn mark_tag_artifact(&self, document: u64, num: u32, generation: u16) -> Result<DocumentSummary, BridgeError> {
        {
            let mut session = self.lock()?;
            let edit = {
                let tags = document_of(&session, document)?.tags();
                Edit::MarkTagArtifact { object: find_tag(&tags, num, generation)?.object }
            };
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }

    /// Automatically tag PDF.
    pub fn autotag(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), Edit::AutoTagText)?;
        self.summary_of(document)
    }

    /// Tag form fields.
    pub fn autotag_form_fields(&self, document: u64) -> Result<DocumentSummary, BridgeError> {
        self.lock()?.apply(doc(document), Edit::AutoTagFormFields)?;
        self.summary_of(document)
    }
}

// MARK: - Accessibility

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum A11yStatus {
    Passed,
    Failed,
    Manual,
    Skipped,
}

impl From<Status> for A11yStatus {
    fn from(s: Status) -> Self {
        match s {
            Status::Passed => A11yStatus::Passed,
            Status::Failed => A11yStatus::Failed,
            Status::Manual => A11yStatus::Manual,
            Status::Skipped => A11yStatus::Skipped,
        }
    }
}

/// One rule of the full check (32 in all).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct A11yRuleInfo {
    pub id: String,
    pub category: String,
    pub name: String,
    pub description: String,
    pub explanation: String,
    pub on_by_default: bool,
    /// Has an automatic (or guided) fix.
    pub fixable: bool,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct A11yFinding {
    pub message: String,
    pub page: Option<u32>,
    pub tag_num: Option<u32>,
    pub tag_generation: Option<u16>,
    /// Where it is on its page (view points), when located.
    pub rect: Option<DisplayRect>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct A11yRuleResult {
    pub rule: String,
    pub status: A11yStatus,
    pub findings: Vec<A11yFinding>,
}

/// The checker's options: the rules to run and the pages (0-based; `None` all pages).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct A11yCheckOptions {
    pub rules: Vec<String>,
    pub pages: Option<Vec<u32>>,
    /// Rules skipped by hand: reported Skipped with no findings.
    pub skipped: Vec<String>,
}

fn fixable(rule: Rule) -> bool {
    matches!(rule, Rule::PrimaryLanguage | Rule::Title | Rule::TabOrder)
}

/// The categories, in panel order.
#[uniffi::export]
pub fn a11y_categories() -> Vec<String> {
    Category::ALL.iter().map(|c| c.label().to_owned()).collect()
}

/// Every rule, in check order.
#[uniffi::export]
pub fn a11y_rules() -> Vec<A11yRuleInfo> {
    Rule::ALL
        .into_iter()
        .map(|r| A11yRuleInfo {
            id: r.id().to_owned(),
            category: r.category().label().to_owned(),
            name: r.name().to_owned(),
            description: r.description().to_owned(),
            explanation: r.explanation().to_owned(),
            on_by_default: r.on_by_default(),
            fixable: fixable(r),
        })
        .collect()
}

fn run_check(d: &Document, options: &A11yCheckOptions) -> Result<a11y::Report, BridgeError> {
    let rules: BTreeSet<Rule> = options.rules.iter().filter_map(|id| Rule::from_id(id)).collect();
    let pages = options.pages.as_ref().map(|p| p.iter().map(|v| index(*v)).collect());
    let mut report = d
        .accessibility_check(&a11y::Options { rules, pages })
        .ok_or_else(|| edit_error("This document can't be checked: it couldn't be read for editing"))?;
    let skipped: HashSet<&str> = options.skipped.iter().map(String::as_str).collect();
    for r in report.results.iter_mut().filter(|r| skipped.contains(r.rule.id())) {
        r.status = Status::Skipped;
        r.findings.clear();
    }
    Ok(report)
}

#[uniffi::export]
impl Engine {
    /// Check for accessibility (or Find untagged content, with its three rules).
    pub fn accessibility_check(&self, document: u64, options: A11yCheckOptions) -> Result<Vec<A11yRuleResult>, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let report = run_check(d, &options)?;
        Ok(report
            .results
            .into_iter()
            .map(|r| A11yRuleResult {
                rule: r.rule.id().to_owned(),
                status: r.status.into(),
                findings: r
                    .findings
                    .into_iter()
                    .map(|f| A11yFinding {
                        rect: match (f.page, f.bbox) {
                            (Some(p), Some(b)) => rect_to_view(d, p, b),
                            _ => None,
                        },
                        message: f.message,
                        page: f.page.map(small),
                        tag_num: f.object.map(|o| o.num),
                        tag_generation: f.object.map(|o| o.generation),
                    })
                    .collect(),
            })
            .collect())
    }

    /// The accessibility report (HTML) for a check with `options`.
    pub fn accessibility_report_html(&self, document: u64, options: A11yCheckOptions, date: String) -> Result<String, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        let report = run_check(d, &options)?;
        Ok(a11y::report_html(&report, &d.name, &date, "en", &a11y::in_english))
    }

    /// Fix a rule with an automatic fix (the title, the tab order). The document language is
    /// chosen in Document Properties instead.
    pub fn accessibility_fix(&self, document: u64, rule: String) -> Result<DocumentSummary, BridgeError> {
        let rule = Rule::from_id(&rule).ok_or_else(|| edit_error(format!("There is no rule named {rule}.")))?;
        {
            let mut session = self.lock()?;
            let edit = document_of(&session, document)?.accessibility_fix(rule, None).map_err(edit_error)?;
            session.apply(doc(document), edit)?;
        }
        self.summary_of(document)
    }
}

/// A tagged figure, for Add alternate text.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FigureRecord {
    /// The figure element's object number.
    pub num: u32,
    pub page: Option<u32>,
    pub alt: Option<String>,
    pub rect: Option<DisplayRect>,
}

/// One figure's new alternate text (`decorative` marks it as decoration instead).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AltTextChange {
    pub figure: u32,
    pub alt: String,
    pub decorative: bool,
}

/// A small picture (premultiplied RGBA8).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct RegionPicture {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

#[uniffi::export]
impl Engine {
    /// The document's tagged figures, in document order.
    pub fn figures(&self, document: u64) -> Result<Vec<FigureRecord>, BridgeError> {
        let session = self.lock()?;
        let d = document_of(&session, document)?;
        Ok(d.figures()
            .into_iter()
            .map(|f| FigureRecord {
                num: f.obj.num,
                rect: match (f.page, f.bbox) {
                    (Some(p), Some(b)) => rect_to_view(d, p, b),
                    _ => None,
                },
                page: f.page.map(small),
                alt: f.alt,
            })
            .collect())
    }

    /// Save & Close: every figure's change as one undo step.
    pub fn set_alternate_texts(&self, document: u64, changes: Vec<AltTextChange>) -> Result<DocumentSummary, BridgeError> {
        let edits: Vec<Edit> = changes
            .into_iter()
            .map(|c| if c.decorative { Edit::MarkDecorative { figure: c.figure } } else { Edit::SetAltText { figure: c.figure, alt: Some(c.alt) } })
            .collect();
        if !edits.is_empty() {
            self.lock()?.apply(doc(document), Edit::Batch { label: "Set alternate text".into(), edits })?;
        }
        self.summary_of(document)
    }

    /// Draw `rect` (view points) of `page`, fitting `max_width` × `max_height` pixels.
    pub fn render_figure_region(
        &self,
        document: u64,
        page: u32,
        rect: DisplayRect,
        max_width: f64,
        max_height: f64,
    ) -> Result<RegionPicture, BridgeError> {
        let (bytes, password) = {
            let session = self.lock()?;
            let d = document_of(&session, document)?;
            (d.bytes.clone(), d.password.clone())
        };
        let (w, h) = (rect.width.max(1.0), rect.height.max(1.0));
        let scale = (max_width / w).min(max_height / h).clamp(0.05, 32.0);
        let tile = pdfcraft_render::Tile {
            x: (rect.x * scale).floor().max(0.0) as u32,
            y: (rect.y * scale).floor().max(0.0) as u32,
            w: (w * scale).ceil().max(1.0) as u32,
            h: (h * scale).ceil().max(1.0) as u32,
        };
        // Shown only in the dialog, so it draws like the viewer (AGENTS.md §1.4).
        let config = pdfcraft_render::RenderConfig { password: password.as_deref().map(Arc::from), ..Default::default() }.on_screen();
        let mut r = pdfcraft_render::PageRenderer::new(bytes, config);
        let out = r.render(pdfcraft_render::RenderRequest {
            page: index(page),
            kind: pdfcraft_render::RequestKind::Pixels,
            tile: Some(tile),
            scale: scale as f32,
            tag: 0,
            preview: false,
        });
        if let Some(e) = out.error {
            return Err(edit_error(e));
        }
        // `Pixels` reads as the raster's bytes (R, G, B, A in memory): one copy of them.
        Ok(RegionPicture { width: out.width, height: out.height, rgba: out.rgba.to_vec() })
    }
}

// MARK: - Compare

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum CompareChangeKind {
    Replaced,
    Inserted,
    Deleted,
}

/// One side of a change: the text and where it is.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CompareSide {
    pub text: String,
    pub page: u32,
    pub rects: Vec<DisplayRect>,
    /// Where the change would be, when the side has no text of its own.
    pub near: Option<DisplayRect>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CompareChange {
    pub kind: CompareChangeKind,
    pub old: CompareSide,
    pub new: CompareSide,
}

/// A region that looks different, page n against page n.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct VisualDifference {
    pub page: u32,
    /// On the new file's page.
    pub rect: DisplayRect,
    /// The same region on the old file's page.
    pub old_rect: Option<DisplayRect>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FileComparison {
    pub changes: Vec<CompareChange>,
    pub visual: Vec<VisualDifference>,
    pub replaced: u32,
    pub inserted: u32,
    pub deleted: u32,
    pub identical: bool,
    /// The pages of the new file this covers (0-based; empty: every page).
    pub pages: Vec<u32>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct MarkedDifferences {
    pub added: u32,
    pub summary: DocumentSummary,
}

/// Compare colours: replaced blue, inserted green, deleted red (RGB 0–1).
#[uniffi::export]
pub fn change_colour(kind: CompareChangeKind) -> Vec<f32> {
    let k = match kind {
        CompareChangeKind::Replaced => pdfcraft_engine::compare::Kind::Replaced,
        CompareChangeKind::Inserted => pdfcraft_engine::compare::Kind::Inserted,
        CompareChangeKind::Deleted => pdfcraft_engine::compare::Kind::Deleted,
    };
    pdfcraft_engine::compare::colour(k).iter().map(|v| *v as f32).collect()
}

fn side(d: Option<&Document>, s: pdfcraft_engine::compare::Side) -> CompareSide {
    let rects = d.map(|d| s.rects.iter().filter_map(|r| rect_to_view(d, s.page, *r)).collect()).unwrap_or_default();
    let near = d.and_then(|d| s.near.and_then(|r| rect_to_view(d, s.page, r)));
    CompareSide { text: s.text, page: small(s.page), rects, near }
}

fn pages_of(pages: &[u32]) -> Vec<usize> {
    pages.iter().map(|p| index(*p)).collect()
}

#[uniffi::export]
impl Engine {
    /// Compare files: the text differences from `old` to `new` on `pages` of `new` (0-based; empty:
    /// every page), and the regions that look different.
    pub fn compare_documents(&self, old: u64, new: u64, pages: Vec<u32>) -> Result<FileComparison, BridgeError> {
        let session = self.lock()?;
        let wanted = pages_of(&pages);
        let result = session.compare_pages(doc(old), doc(new), &wanted)?;
        let mut visual = session.compare_visual(doc(old), doc(new), 72.0).unwrap_or_default();
        if !wanted.is_empty() {
            visual.retain(|(page, _)| wanted.contains(page));
        }
        let (old_doc, new_doc) = (session.get(doc(old)), session.get(doc(new)));
        let count = |k| small(result.count(k));
        use pdfcraft_engine::compare::Kind as K;
        let (replaced, inserted, deleted, identical) = (count(K::Replaced), count(K::Inserted), count(K::Deleted), result.identical());
        let changes = result
            .changes
            .into_iter()
            .map(|c| CompareChange {
                kind: match c.kind {
                    K::Replaced => CompareChangeKind::Replaced,
                    K::Inserted => CompareChangeKind::Inserted,
                    K::Deleted => CompareChangeKind::Deleted,
                },
                old: side(old_doc, c.old),
                new: side(new_doc, c.new),
            })
            .collect();
        let visual = visual
            .into_iter()
            .filter_map(|(p, r)| {
                let rect = new_doc.and_then(|d| rect_to_view(d, p, r))?;
                Some(VisualDifference { page: small(p), rect, old_rect: old_doc.and_then(|d| rect_to_view(d, p, r)) })
            })
            .collect();
        Ok(FileComparison { changes, visual, replaced, inserted, deleted, identical, pages })
    }

    /// Mark as comments: the differences as highlights and notes in `new` (one undo step).
    pub fn mark_differences(&self, old: u64, new: u64, pages: Vec<u32>) -> Result<MarkedDifferences, BridgeError> {
        let added = self.lock()?.mark_differences_of(doc(old), doc(new), &pages_of(&pages))?;
        Ok(MarkedDifferences { added: small(added), summary: self.summary_of(new)? })
    }

    /// Report…: the compare report as a new PDF (not opened).
    pub fn compare_report(&self, old: u64, new: u64, pages: Vec<u32>) -> Result<Vec<u8>, BridgeError> {
        let bytes = self.lock()?.compare_report_of(doc(old), doc(new), &pages_of(&pages))?;
        Ok(bytes.as_ref().clone())
    }
}

// MARK: - Guided actions

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ActionStep {
    pub id: String,
    pub label: String,
    /// The step's text, for steps that take one.
    pub arg: Option<String>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct GuidedAction {
    pub name: String,
    pub description: String,
    pub steps: Vec<ActionStep>,
    pub builtin: bool,
}

fn step_record(s: &pdfcraft_engine::actions::Step) -> ActionStep {
    ActionStep { id: s.id().to_owned(), label: s.label().to_owned(), arg: s.arg().map(str::to_owned) }
}

fn action_of(a: &GuidedAction) -> pdfcraft_engine::actions::Action {
    pdfcraft_engine::actions::Action {
        name: a.name.clone(),
        description: a.description.clone(),
        steps: a.steps.iter().filter_map(|s| pdfcraft_engine::actions::Step::from_id(&s.id, s.arg.as_deref().unwrap_or(""))).collect(),
        builtin: a.builtin,
    }
}

/// the upstream app's own actions.
#[uniffi::export]
pub fn builtin_actions() -> Vec<GuidedAction> {
    pdfcraft_engine::actions::builtin()
        .iter()
        .map(|a| GuidedAction {
            name: a.name.clone(),
            description: a.description.clone(),
            steps: a.steps.iter().map(step_record).collect(),
            builtin: true,
        })
        .collect()
}

/// Every step an action can run, in the Add-step menu's order.
#[uniffi::export]
pub fn action_steps() -> Vec<ActionStep> {
    pdfcraft_engine::actions::Step::all().iter().map(step_record).collect()
}

/// Run `action` on one file's bytes; the result's bytes.
#[uniffi::export]
pub fn run_action(action: GuidedAction, name: String, bytes: Vec<u8>) -> Result<Vec<u8>, BridgeError> {
    let result = pdfcraft_engine::actions::run_on(&action_of(&action), &name, Arc::new(bytes), |_, _| {}).map_err(edit_error)?;
    Ok(result.bytes.as_ref().clone())
}

// MARK: - JavaScript

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum ScriptRequest {
    Print,
    GoToPage {
        page: u32,
    },
    LaunchUrl {
        url: String,
    },
    Submit {
        url: String,
    },
    SaveAs,
    /// Show (or hide, when showing) a side panel: bookmarks, pages, attachments, signatures, layers.
    ShowPanel {
        panel: String,
    },
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ConsoleRun {
    /// Lines for the console log, after the echoed input.
    pub lines: Vec<String>,
    /// The messages the script showed (`app.alert`), in order.
    pub alerts: Vec<ScriptMessage>,
    pub requests: Vec<ScriptRequest>,
    pub summary: DocumentSummary,
}

/// A message a script showed: its text, the title it gave, and its icon (`app.alert`'s
/// `nIcon`: error, warning, question or status).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ScriptMessage {
    pub text: String,
    pub title: Option<String>,
    pub icon: ScriptMessageIcon,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ScriptMessageIcon {
    Error,
    Warning,
    Question,
    Status,
}

pub(crate) fn script_message(m: pdfcraft_engine::js::Message) -> ScriptMessage {
    use pdfcraft_engine::js::MessageIcon;
    let icon = match m.icon {
        MessageIcon::Error => ScriptMessageIcon::Error,
        MessageIcon::Warning => ScriptMessageIcon::Warning,
        MessageIcon::Question => ScriptMessageIcon::Question,
        MessageIcon::Status => ScriptMessageIcon::Status,
    };
    ScriptMessage { text: m.text, title: m.title.filter(|t| !t.trim().is_empty()), icon }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct DocumentJavaScript {
    pub name: String,
    pub script: String,
}

#[uniffi::export]
impl Engine {
    /// Preferences ▸ JavaScript ▸ Enable Acrobat JavaScript.
    pub fn review_javascript_enabled(&self) -> Result<bool, BridgeError> {
        Ok(self.lock()?.javascript())
    }

    /// The JavaScript console's Run: evaluate `script` in the document.
    pub fn run_console_script(&self, document: u64, script: String) -> Result<ConsoleRun, BridgeError> {
        use pdfcraft_engine::js::{Panel, Request};
        let outcome = self.lock()?.run_javascript(doc(document), &script, None)?;
        let mut lines = outcome.console.clone();
        match &outcome.error {
            Some(e) => lines.push(format!("Error: {e}")),
            None => lines.extend(outcome.result.clone()),
        }
        let requests = outcome
            .requests
            .into_iter()
            .filter_map(|r| match r {
                Request::Print => Some(ScriptRequest::Print),
                Request::GoToPage(p) => Some(ScriptRequest::GoToPage { page: small(p) }),
                Request::LaunchUrl(url) => Some(ScriptRequest::LaunchUrl { url }),
                Request::Submit(url) => Some(ScriptRequest::Submit { url }),
                Request::SaveAs => Some(ScriptRequest::SaveAs),
                Request::ShowPanel(p) => Some(ScriptRequest::ShowPanel {
                    panel: match p {
                        Panel::Bookmarks => "bookmarks",
                        Panel::Pages => "pages",
                        Panel::Attachments => "attachments",
                        Panel::Signatures => "signatures",
                        Panel::Layers => "layers",
                    }
                    .into(),
                }),
                Request::Focus(_) | Request::Beep | Request::Reset(_) => None,
            })
            .collect();
        Ok(ConsoleRun { lines, alerts: outcome.alerts.into_iter().map(script_message).collect(), requests, summary: self.summary_of(document)? })
    }

    /// Document JavaScripts, in name order.
    pub fn document_scripts(&self, document: u64) -> Result<Vec<DocumentJavaScript>, BridgeError> {
        let session = self.lock()?;
        Ok(document_of(&session, document)?.document_scripts().into_iter().map(|(name, script)| DocumentJavaScript { name, script }).collect())
    }

    /// Add or replace (`script`) or delete (`None`) document script `name`.
    pub fn set_document_script(&self, document: u64, name: String, script: Option<String>) -> Result<DocumentSummary, BridgeError> {
        let name = name.trim().to_owned();
        if name.is_empty() {
            return Err(edit_error("Give the script a name."));
        }
        self.lock()?.apply(doc(document), Edit::SetDocumentScript { name, script })?;
        self.summary_of(document)
    }
}

#[cfg(test)]
#[path = "../../tests/review_tools/unit.rs"]
mod tests;
