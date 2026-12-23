# pdfcraft-optimize

Layer L4: the PDF Optimizer (execution plan M11.1; Acrobat's Reduce File Size and Optimize PDF ▸
Advanced optimization).

```rust
let report = optimize(&mut doc, &Settings::default())?;   // Reduce File Size's choices
let report = optimize(&mut doc, &Preset::Mobile.settings())?; // smaller, for screens
// Or with progress: called before each image and the clean-up; `false` cancels.
let report = optimize_with_progress(&mut doc, &settings, &mut |stage| keep_going)?;
```

- **Presets:** Standard (Reduce File Size's choices: images above 225 ppi to 150 ppi, JPEG
  medium), Mobile (above 144 ppi to 96 ppi, JPEG high), as in Acrobat's Settings menu, and
  Maximum (Standard with every lossless effort, below). In
  both, black-and-white images are averaged down to 300 ppi above 450 ppi, and stored as the
  smaller of CCITT Group 4 and a lossless JBIG2 generic region whenever that is smaller.
- **Merge image fragments** (`fragments`, on by default): some PDF printers draw a page picture
  as thousands of images one pixel row high. Runs of upright 8-bit grey or RGB images in one
  colour space, sharing their left and right edges and stacked edge to edge (at least four,
  drawn with nothing else between them), become one lossless image at their finest resolution,
  which the image settings then resample; the strips are dropped by Clean Up. A real page
  printed this way went from 4.3 MB to 231 KB (Standard) and 161 KB (Mobile). Not merged yet:
  side-by-side tiles, rotated strips, masks. Content arrays use the shared space boundary
  policy, so trailing comments, split operands and graphics state keep their meaning after merging.
- **Images:** the effective resolution of each image is measured where pages draw it (the CTM
  through form XObjects, up to 12 deep; the smallest over all uses).
  Page-local `/UserUnit` scaling is included, so large-format pages are measured in physical inches.
  If a use can't be
  measured (forms nested deeper, or drawn too many times), no image is resampled. Colour and grayscale images above a
  threshold are resampled with a bicubic (Catmull-Rom) filter to a target resolution and
  stored as JPEG (Acrobat's quality steps) or ZIP; soft masks are resampled with their image. A
  stencil `/Mask` has its own resolution, so the picture changes under it and it stays as it is.
  An image is replaced only if the result is smaller. Images over 80 million pixels are left
  alone by the image steps, here and below, whatever their settings (memory); Clean Up may still
  Flate an unfiltered or LZW one. Left alone by these colour and grey
  settings: CMYK and other colour spaces, image masks, colour-key masks, decode arrays, more than 8 bits, JPEG 2000,
  JBIG2 and CCITT (black-and-white images, CCITT and JBIG2 among them, are below). A JPEG is read with
  its colour transform (an Adobe marker's, else `/ColorTransform`, ISO 32000-2 §7.4.8), so one
  stored untransformed keeps its colours; one whose marker and `/ColorTransform` disagree is left
  alone, since readers differ on which wins. Samples are read with `/DecodeParms` given by
  reference too, the numbers inside included (`Document::with_direct_parms`), here and below:
  without them a predictor's tag bytes would shift every row of an image written back.
- **Monochrome images** (`Settings::mono`, `MonoSettings::REDUCE` by default: to 300 ppi above
  450 ppi, `MonoCompression::Jbig2Lossless`, the smaller of CCITT Group 4 and a JBIG2 generic
  region: MQ arithmetic coding, template 0 with its nominal adaptive pixels, typical prediction,
  and no symbols, so no mark can ever stand in for another; a Group 4 image alone is decoded to
  be stored again, as a generic region is usually a fifth to a third smaller. On black-and-white
  scans of the showcase's first four pages at 300 dpi, stored as Group 4, the images went from
  122.9 KB to 80.6 KB; Group 4 alone left them as they were). Black-and-white images are a 1-bit image with one colour component
  (grey, indexed, a separation) or an image mask, stored with no filter, with general-purpose ones
  or with CCITT fax or JBIG2 after any of those (decoded by `Document::decoded_image_within`, no further
  than its rows can need; byte-aligned Group 3 with end-of-line codes but none before the first
  row, not as T.4 sends them, is read as PdfCraft draws it, which at `/K 0` may be other rows than
  were coded, and an image stored again keeps them). Packed to one bit first, unless a colour-key `/Mask` is in the image's
  own values: eight-bit grey of only 0 and 255; eight-bit `DeviceRGB` of only black and white,
  which becomes `DeviceGray` (not calibrated RGB or RGB with a profile, nor one drawn or listed
  where `/DefaultGray` or `/DefaultRGB` is in force, which would then draw it otherwise, nor one
  referred to from anywhere but the page and form resources the optimizer reads, where they may
  be: an annotation's appearance or a pattern drawing it, directly or through resources or a form
  it shares with a page, or another image's `/Alternates`; nor one whose soft mask has a
  `/Matte`); and an indexed image of 2, 4 or 8 bits that uses only palette entries
  0 and 1, which keeps its palette, whatever its two colours. A decode array stays when it means
  the same at one bit (grey's, or RGB's if the same for each component, as grey's), and an indexed
  image's default one goes, as the default at one bit; otherwise the image is left alone. The grey
  or colour settings take a packed image instead when they make it smaller still, its soft mask
  counted (resampled with it there, kept as it is here), as they can a dithered scan by
  downsampling it to JPEG.
  - **Downsampling:** one whose effective resolution is above `above_ppi` is averaged down to
    `target_ppi`: each new pixel takes the sample covering more of its area, and the dark one on a
    tie, so a dark line half a new pixel wide stays: black in grey, the painted part of an image
    mask (a 0, or a 1 with an inverting decode array), and the darker of an indexed image's two
    palette entries. Only images whose dark sample is known so are averaged: `DeviceGray` (grey and
    RGB packed to one bit among them), image masks, and indexed images over `DeviceGray` or
    `DeviceRGB`, whose palette is read (Rec. 601 luma for RGB; a table of at most 4 KiB), with no
    decode array or one of two different numbers, and not drawn or listed where `/DefaultGray` or
    `/DefaultRGB` is or may be in force (an indexed image referred to from beyond the page and form
    resources read, as an annotation's appearance, may be). Not one with a colour key, which can
    hide the dark sample a tie would go to. Not a separation or a DeviceN, whose tint transform isn't read, calibrated or ICC
    grey, or an indexed image over another base or whose two entries look alike. Not one with a soft mask, whose own size would have to
    follow; not a halftone or a dither, most of whose new pixels would cover both black and white,
    so that taking the sample covering more would turn its tones solid (a 50% screen black, a 25%
    one white), nor one with a square of four new pixels that each would, as a small screened
    picture on a white page has: ragged scanned text has such squares along its strokes too, and
    is then left at its resolution. And not one wider than a fax row
    (`pdfcraft_filters::MAX_CCITT_COLUMNS`), as the averaging keeps a counter for each column. On a
    600 ppi page of text that is averaged, Group 4 at 300 ppi is about half the size.
  - **Compression:** CCITT Group 4 (`pdfcraft_filters::encode_g4`), or 1-bit Flate when that is
    smaller, which only a resampled image or one packed from more bits may be: a 1-bit image that
    is only stored again becomes Group 4 or stays. Group 4 alone is only decoded to be resampled, and so is JBIG2 alone when Group 4 is asked for;
    Group 3, or Group 4 inside another filter such as `ASCII85Decode`, is stored again as Group 4
    alone when that is smaller. Damaged Group 3 with end-of-line codes is stored as the decoder
    recovers it, a bad row picked up again at the next code, as it reports no damage there; without
    them, damage stops the decoding and the image is left alone. JBIG2 inside another filter, or
    alone when JBIG2 is asked for, is stored again as the compression asks when that is smaller (as JBIG2 symbols where
    its own coding is a generic region, say); a symbol-coded scan, averaged, loses its exact
    repeats and often comes out larger, and then stays as it is. A JBIG2 image stored again refers to no
    `/JBIG2Globals` of its own. With JBIG2 asked for, the images stored as JBIG2, up to 16 at a
    time, then share one symbol dictionary in a new `/JBIG2Globals` stream, holding the marks found
    in more than one of them: those that come out smaller that way, when together they save more
    than it takes. Only images that redaction can store again without it share one: image masks
    and DeviceGray images named directly, of at most 64 Mi pixels (redaction's limit,
    `pdfcraft_cos::MAX_REDACTED_IMAGE_PIXELS`); others are coded alone.
    Redacting one of them stores the others of its group again without it, so the group keeps that
    to 15 images, and each image's decode reads the dictionary of 16 at most. A
    JBIG2 image whose page isn't its size (PdfCraft's
    renderer draws the whole page into the image) is left alone. With Retain, a resampled image
    keeps its kind of compression (CCITT, JBIG2, or Flate) and nothing else changes; an image of
    more bits is then left to the grey or colour settings. Every change is kept only when it is
    smaller as stored.
  - Apart from the downsampling it is lossless: the samples keep their meaning, so the colour
    space, decode array and `/Mask` stay, but for packed RGB, which becomes grey with one decode
    pair. Group 4 wins on scans, whose ragged edges defeat Flate; on clean computer-drawn 1-bit
    art Flate can be smaller. Not yet: inline images, an image's own `/SMask` or `/Mask`
    image (only images drawn on a page are visited), Group 4 for rows wider than 32,767
    samples, and JBIG2 past 65,535 samples on a side, where the decoder stops (its 2^28 in all
    is past the 80 million pixels above).

  - Lossless JBIG2 uses bounded generic-region encoding or exact-copy symbol dictionaries when
    smaller, a dictionary shared by up to 16 images when that is smaller still. No lossy symbol substitution is used. Export, redaction and this step read JBIG2
    images, with bounded shared globals. All of a run's images share one allowance of decoding
    (`pdfcraft_cos::ImageBudget`), filters, decoders and pixels alike, JPEG samples and merged
    pictures too: about
    1,000 scanned pages' worth, plus more for each byte of the file, enough to decode a stream
    about 8 times at Flate's best. Images past it stay as they are, and `Report::images_refused`
    counts those the image step read. Streams it only stores with Flate (below) aren't counted.
- **Discard objects:** thumbnails, alternate images, document tags, print settings.
- **Clean up:** Flate for streams with no filter; for streams with an outer ASCII85 or ASCIIHex
  layer, that layer is removed when the result is smaller (the inner filters keep their encoded
  bytes; streams with `/DecodeParms`, images and object streams keep their ASCII layer. LZW-compressed
  streams, content and images alike, are decoded and stored with Flate instead (Acrobat's "In
  streams that use LZW encoding, use Flate instead"), from the run's allowance, past which they
  stay LZW: a predictor carries over to Flate without
  `EarlyChange`, filters applied before the LZW one go with it and those after it keep their
  bytes. A stream whose LZW data doesn't decode cleanly is left as it is. Not yet: inline images.

**Scans** (`mrc_scans`, on in Reduce File Size): mixed raster content. A page that draws one
8-bit grey or RGB image of at least 200 ppi over at least 90 % of it, and nothing else that shows
(an invisible OCR text layer is fine), is split into a 1-bit text mask at the scan's resolution
(300 ppi at most, stored as the smaller of a JBIG2 generic region and Group 4), a background with
the text taken out and filled in from the paper around it at two thirds of the colour target (the
target where the page has pictures), as JPEG, and the text's colour: one colour drawn through the
mask as an image mask, or a 50 ppi image with the mask as its `/Mask` (§8.9.6.3). The image object
becomes a form of the unit square drawing the layers. Ink is what is 64 levels darker than the
paper around it, block by block; blocks of many middle tones, of no paper, or of more ink than
paper are pictures and stay in the background; a page of more than 60 % pictures, or whose layers
would differ from the scan by more than 4 levels on average or 24 in any 16 × 16 square's mean, is
left to the image settings; and the layers are kept only when smaller than those would make it.
On colour scans of the showcase's first four pages at 300 dpi (JPEG 90, 3.54 MB), Reduce File
Size went from 501 KB (resampled to 150 ppi, JPEG 60) to 301 KB, three pages split (the dark cover
stays one image), with a mean render difference from the scans of 1.48 levels against 1.76 and
99.9 % of the text still dark.

**Maximum** (`Preset::Maximum`: Reduce File Size's choices with `max_effort` and
`round_numbers`). `max_effort` inflates every Flate stream (its predictor left applied, so its
parameters stay true) and deflates it again with Zopfli (`pdfcraft_filters::encode_flate_max`, 10
rounds under 256 KB, 4 under 2 MB, 2 above; zlib level 9 past 48 MB in a run), on every core, kept
when smaller; and writes JPEGs progressive (spectral selection, the smallest of three scripts)
when that is smaller than baseline. `round_numbers` writes the numbers of page content and form
XObjects with five significant digits, at least two decimals and at most eight, keeping a stream
only when it reads back whole and comes out smaller. On the showcase: Reduce File Size 1,592,775
bytes, rounded numbers alone 1,555,469, Zopfli alone 1,465,626, Maximum 1,431,083 (−10.2 %), with a
mean render difference from Reduce of 0.001 levels; it took 13 s against 0.2 s (release build,
ten cores). The photo album: 244,285 → 236,326 bytes from progressive JPEGs.

**Target size** (`pdfcraft_engine::optimizer`, `Session::target_size_job`): the finest copy under a
byte budget. Levels from 0 (images to 300 ppi above 450, JPEG 90) to 1 (60 ppi, JPEG 15,
black-and-white to 150 ppi) move resolution geometrically and quality evenly
(`target_settings`); the search optimizes at 0 (kept if it fits), at 1 (returned, marked not
reached, if even that doesn't fit), then binary-searches between them, at most 7 optimizations,
cancellable between and within them. A generated album of three 2400 × 1800 photos (7.0 MB;
Reduce File Size 175 KB) asked for half of Reduce's size came out at 84 KB, level 0.66 (JPEG 41,
104 ppi), in 7 tries. `Session::estimate_optimized_size` gives a quick preview: exact (the whole
document optimized) up to 32 MB or 8 pages, else 8 pages spread through it optimized alone and
their ratio applied (a 12-page album: 799,029 estimated, 798,517 actual).

**Duplicates** (`dedupe_streams`, on in Reduce File Size): before the images, streams whose
dictionaries agree apart from their encoding (`/Filter`, `/DecodeParms`, `/Length`, `/DL`) and
whose data decodes (strictly, within the run's allowance) to the same bytes are given the smallest
copy's encoding, and `pdfcraft_organize::dedupe_resources` then keeps one of each set of identical
objects, fonts whose font files merged among them, rewriting references. Streams ending in an
image codec, or whose filters or parameters can't be read for certain, compare as stored. Combine
Files already shares what is the same byte for byte, so the showcase combined with itself gains
nothing more; combined with a copy whose streams another writer stored differently (unfiltered),
Reduce File Size went from 3.12 MB without duplicate removal to 1.59 MB with it (1,292 objects).

The engine runs Remove Hidden Information (`pdfcraft-redact`) for the user-data categories,
then this, then (with `dedupe_streams`) merges what is identical afterwards and writes a full, compressed save
(`pdfcraft_engine::optimizer::OptimizeJob`, which the UI runs on a worker thread with a
progress bar). JPEG decoding comes from `zune-jpeg` (the decoder behind `image` and the
renderer), resampling from the `image` crate. JPEG encoding is `pdfcraft_filters::encode_dct`:
baseline, with Huffman tables made for each image and, below quality 90, chroma at half the
resolution each way (4:2:0). At the same quality (the same quantization tables) the tables alone
save 5 to 15 % over the example tables the `image` crate's encoder uses, losing nothing; with the
chroma subsampled, Reduce File Size's images of a generated photo album came out 44 % smaller
(433 KB → 243 KB for six 2400 × 1800 photos), and the showcase fixture's 35 % (35.3 KB → 23.0 KB),
for a mean render difference of 0.9 against 0.6 levels of 255 from the originals.

## Target PDF version: partial compatibility

The target selects the header version, clears the catalog `/Version`, controls object
streams (disabled for PDF 1.4), and checks encryption requirements. It does **not**
detect or convert content newer than the target: optional content, JPEG 2000 images,
16-bit images, OpenType fonts and PDF 2.0 features can remain. A PDF 1.4 header
therefore does not guarantee compatibility with PDF 1.4 readers or validators.
`optimize.compatibility-level` remains partial until content compatibility is checked.
