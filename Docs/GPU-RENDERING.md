# GPU page rendering (prototype)

Status: prototype in `crates/render-gpu` (`pdfcraft-render-gpu`), not wired into the app. Measured
2026-11-10 on an Apple M5 Pro (Metal) with `Fixtures/showcase.pdf`.

## How pages are drawn today

`pdfcraft-render` (`raster.rs`) calls `hayro::render_into`, which runs `hayro_interpret::interpret_page`
against hayro's `Renderer`, an implementation of `hayro_interpret::Device`
(`vendor/hayro-interpret/src/device.rs`). The device receives:

| Device call | What it carries |
| --- | --- |
| `draw_path`, `draw_rect` | a `BezPath` in user space, its transform, a `Paint` (solid colour, shading pattern or tiling pattern) and fill rule or stroke properties |
| `draw_glyph` | an outline glyph (a path) or a Type 3 glyph (a content stream to interpret), fill / stroke / clip / invisible |
| `draw_image` | a raster or stencil image, decoded on demand through `with_rgba` / `with_stencil` at a requested size |
| `push_clip_path` / `pop_clip_path` | a device-space clip path and fill rule |
| `push_transparency_group` / `pop_…` | opacity, optional soft mask, blend mode |
| `set_soft_mask`, `set_blend_mode` | ExtGState mask and blend mode for following draws |
| PdfCraft patches | knockout groups (`set_knockout`, erase passes, per-mode passes), isolated DeviceCMYK groups, annotations (reading colours) |

hayro's `Renderer` (`vendor/hayro/src/renderer.rs`, 3200 lines, most of it PdfCraft patches) turns these
into `vello_cpu::RenderContext` calls: paths, layers, `Mask`s rendered as full-canvas pixmaps, image
resampling on the CPU (area shrink, Catmull-Rom), shading textures, tiling cells rendered into pixmaps.

## What maps onto vello's `Scene`

`crates/render-gpu/src/device.rs` implements the same trait onto `vello::Scene` (vello 0.11, wgpu 30).

| PDF feature | vello Scene | Notes |
| --- | --- | --- |
| Fills, even-odd and non-zero | `Scene::fill` | direct |
| Strokes, joins, caps, miter, dashes | `Scene::stroke` with a `kurbo::Stroke` | direct; minimum 1 px width (¼ px for text) and dash limits copied from the CPU renderer |
| Glyph outlines | `fill`/`stroke` of the cached outline | Type 3 glyphs are interpreted into the same device |
| Clip paths | `push_clip_layer` | direct |
| Transparency groups, opacity, blend modes (all 16) | `push_layer(Mix, alpha)` | direct; groups with opacity 1, Normal and no mask are recorded on their own and only wrapped in a layer if their content blends (keeps the layer stack shallow, see below) |
| Blend mode on a single draw (`/BM` in ExtGState) | a layer around the draw | bounded to the draw's box |
| Soft masks, alpha | `push_layer(Compose::DestIn)` with the mask content | exact |
| Soft masks, luminosity | `push_luminance_mask_layer` | exact; `/BC` drawn as a backdrop fill |
| Mask transfer function `/TR` | identity, or `1 − x` as `DestOut` / Difference from white | any other function is ignored and counted |
| Axial and radial shadings | native `Gradient` (hayro's `as_svg_gradient` approximation) | vello's linear gradients are wrong under non-uniform transforms (it transforms the end points and keeps isolines perpendicular); the device maps the gradient into device space first |
| Function, mesh shadings and shadings that don't fit a gradient | texture sampled on the CPU (≤ 1024² texels, bilinear) | |
| Raster images, stencil masks, SMask / alpha | `draw_image` with straight-alpha RGBA | images drawn much smaller than their resolution are box-shrunk on the CPU first (the GPU samples without mipmaps); masks of another size are resampled nearest |
| Tiling patterns | the cell is recorded once at device resolution and appended at every step under a clip of the shape | vector, so no cell pixmap; capped at 20 000 cells |

## What does not map (or not yet)

- **Knockout groups** (PdfCraft patch 39/67): vello has no knockout or `Compose::Copy` per element inside a
  layer stack the way the CPU erase passes use it. Drawn as ordinary groups (counted). Doable with extra
  layers per element, at a cost.
- **Isolated DeviceCMYK groups** (patch 70): blending happens in RGB. vello has no CMYK blending space.
- **Non-isolated groups**: like the CPU renderer, every group layer is isolated.
- **Blend modes inside nested clip layers**: vello issue #1198 (blends inside `push_clip_layer` don't see
  the backdrop outside the clip). Counted as `blends_in_clips`; no visible error on the showcase.
- **Arbitrary `/TR` functions** on soft masks.
- **Reading colours** (`ColorReplacement`) and the ink passes of CMYK groups: not implemented in the
  prototype (straightforward for colours, not for ink passes).
- **Anti-aliasing**: vello GPU's area AA versus vello_cpu's analytic AA differ by a level or two on glyph
  edges; this is most of the 0.01-0.05 % difference on text pages.
- **Image filtering**: no mipmaps, bilinear (Medium) or nearest (Low) only; the CPU's area shrink and
  Catmull-Rom differ on detailed images (page 11's fractal: 2 % of pixels > 8/255, all inside the image).
- **vello's fixed GPU buffers.** vello 0.11 sizes its bump buffers by constants (2²¹ lines and segments,
  2²³ PTCL words, 4096 blend-stack spill slots of 16×16 px). It has no robust memory yet: when a render
  overflows, the whole render comes out empty (black), with no error. The first prototype failed this way on
  4 of 13 pages at 400 dpi; bounding every layer to the clip box and skipping no-op group layers fixed all of
  them, and 1024² tiles bound the per-render tile count further. A production path must detect overflow
  (read back vello's bump counters, or render a canary) and fall back to the CPU.
- **Image atlas**: all images of one render share one atlas of at most 8192²; images are capped at 4096 a
  side and shading textures at 1024 a side.

## Cost of wgpu

- **Binary size**: a release binary rendering pages with the CPU path is 5.1 MB stripped; the same binary
  with the GPU path is 10.2 MB: **+5.1 MB** (wgpu-core, wgpu-hal Metal, naga, vello and its shaders).
  wgpu's default features are on; disabling those the app doesn't need (GL, Vulkan portability, SPIR-V)
  should cut part of it.
- **Startup**: creating the device and compiling vello's area-AA pipelines took **674 ms the first time**
  and **18-24 ms afterwards** (Metal's shader cache). A first launch would pay the 0.7 s unless pipelines
  are built in the background or cached (`wgpu::PipelineCache`).
- **Licences**: every crate added is MIT, Apache-2.0, Zlib, ISC or dual-licensed with one of them
  (vello's WGSL shaders: Apache-2.0 OR MIT OR Unlicense). Checked with `cargo metadata` against
  deny.toml's allow list (cargo-deny is not installed on this machine).

## Results

`cargo run --release -p pdfcraft-render-gpu --bin gpu_bench -- Fixtures/showcase.pdf <out-dir> 5`
(median of 5 runs; CPU is hayro on vello_cpu single-threaded, as one render worker runs it; GPU total is
interpreting the page into a scene plus rasterizing and reading back).

| | 144 dpi (1224×1584) | 400 dpi (3400×4400) |
| --- | --- | --- |
| CPU, 13 pages | 459 ms | 1952 ms |
| GPU, 13 pages | 265 ms (1.7×) | 413 ms (4.7×) |
| GPU raster + readback per page | 3-6 ms | 10-22 ms |
| Mean absolute difference | 0.115 / 255 | 0.099 / 255 |
| Pixels differing by > 8/255 | 0.30 % mean, 2.1 % worst (page 11, image filtering) | 0.25 % mean, 2.1 % worst |

Almost all of the speed-up comes from two pages: page 1 (93 → 13 ms at 144 dpi, 615 → 31 ms at 400 dpi) and
page 9 (139 → 18 ms, 945 → 32 ms), both full of soft masks, which the CPU renders as full-canvas pixmaps.
On the other 11 pages the GPU is 0.7-1.5× the CPU: their time is interpretation (content parsing, Type 3
glyph streams, image decoding), which both paths share, and vello_cpu rasterizes them in a few ms anyway.

Tiles: a page is recorded once and each 1024² tile is the scene appended under an offset
(`render_scene_tile`). The stitched tiles differ from the CPU exactly as the whole-page GPU render does,
and a tile cut this way is pixel-identical to the same tile recorded with its own viewport (`record_page`
with a `Tile`, the CPU path's `x_offset`/`y_offset`). 20 tiles of a 400 dpi page cost 34-62 ms of GPU time (about 2 ms per
tile, mostly submission and readback).

## Recommendation

**Don't adopt it as the renderer now; consider it later for the cases it wins, with CPU fallback.**

- For typical pages the GPU path is no faster: the shared interpretation cost dominates. A sample of page 4
  is mostly hayro parsing and inflating Type 3 glyph content streams for each glyph drawn; caching those
  (and decoded images) per document would help both paths.
- The two pages where the GPU wins big lose on the CPU to soft masks drawn as full-canvas pixmaps. Bounding
  `draw_soft_mask` to the clip box in the CPU renderer is a much smaller change that should recover much of
  that time without a GPU.
- vello's GPU renderer still fails silently on overflow, has the linear-gradient and clip/blend bugs above,
  and lacks knockout and CMYK blending, so a production path needs overflow detection and a CPU fallback per
  page or tile anyway, plus +5 MB and a cold-start shader compile.
- If deep zoom (400 dpi and beyond) on mask-heavy or vector-heavy documents becomes the bottleneck, the
  prototype shows the path: record the scene once per zoom level, rasterize tiles on the GPU, and fall back
  to the CPU for pages with knockout or CMYK groups, unrepresentable `/TR`s or an overflow.

## Status (2026-11-10)

Not adopted. The prototype lives on branch `worktree-agent-a35ed597eb5817f4c` (`crates/render-gpu`). Its main win, soft-mask-heavy pages, was largely recovered on the CPU by evaluating soft-mask transfer functions through a 256-entry table (pages 1 and 9 of the showcase: 97→49 ms and 143→34 ms at 144 dpi, 656→226 ms and 954→163 ms at 400 dpi; identical pixels).
