//! Page rasters. Requests go to the document's render pool (worker threads); the app collects
//! finished rasters with [`Engine::take_rendered`].

use pdfcraft_render::{RenderRequest, RequestKind, Tile};

use crate::{BridgeError, Engine, doc};

#[derive(Clone, Debug, uniffi::Record)]
pub struct RenderJob {
    pub page: u32,
    /// Device pixels per PDF point.
    pub scale: f32,
    /// Render only this region, in device pixels at `scale`; whole page when absent.
    pub tile_x: Option<u32>,
    pub tile_y: Option<u32>,
    pub tile_width: Option<u32>,
    pub tile_height: Option<u32>,
    /// Echoed back, to match results to requests (zoom generation, thumbnail or page).
    pub tag: u64,
    /// Low-detail preview (thumbnails, placeholders). Never for a final render.
    pub preview: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct RenderedImage {
    pub page: u32,
    pub tag: u64,
    pub scale: f32,
    pub tile_x: Option<u32>,
    pub tile_y: Option<u32>,
    pub width: u32,
    pub height: u32,
    /// Premultiplied RGBA8, row-major, `width * height * 4` bytes. Empty when `error` is set.
    pub rgba: Vec<u8>,
    pub error: Option<String>,
}

#[uniffi::export]
impl Engine {
    /// Replace the document's pending render queue with `jobs` (the visible pages first).
    pub fn request_renders(&self, document: u64, jobs: Vec<RenderJob>) -> Result<(), BridgeError> {
        let session = self.lock()?;
        let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
        let requests = jobs
            .into_iter()
            .map(|j| RenderRequest {
                page: j.page as usize,
                kind: RequestKind::Pixels,
                tile: match (j.tile_x, j.tile_y, j.tile_width, j.tile_height) {
                    (Some(x), Some(y), Some(w), Some(h)) => Some(Tile { x, y, w, h }),
                    _ => None,
                },
                scale: j.scale,
                tag: j.tag,
                preview: j.preview,
            })
            .collect();
        d.renderer.set_queue(requests);
        Ok(())
    }

    /// Finished rasters since the last call (possibly none).
    pub fn take_rendered(&self, document: u64) -> Result<Vec<RenderedImage>, BridgeError> {
        // Only collecting the results needs the session lock. Copying their pixels happens after
        // it is released, so the app's other engine calls (several from the main thread) don't
        // wait on megabytes of copying.
        let finished = {
            let session = self.lock()?;
            let d = session.get(doc(document)).ok_or(BridgeError::NoDocument)?;
            let mut finished = Vec::new();
            while let Some(r) = d.renderer.try_recv() {
                finished.push(r);
            }
            finished
        };
        Ok(finished
            .into_iter()
            .map(|r| RenderedImage {
                page: u32::try_from(r.request.page).unwrap_or(u32::MAX),
                tag: r.request.tag,
                scale: r.request.scale,
                tile_x: r.request.tile.map(|t| t.x),
                tile_y: r.request.tile.map(|t| t.y),
                width: r.width,
                height: r.height,
                rgba: r.rgba.to_vec(),
                error: r.error,
            })
            .collect())
    }
}
