//! What Skia (Chrome's "Save as PDF") writes that CoreGraphics draws differently, so PDFKit,
//! Preview and Quick Look show Fixtures/showcase.pdf's cover with a bar over the subtitle and a
//! flat background: alpha soft masks with a transfer function (ISO 32000-2 §11.6.5.2), and
//! tiling patterns used inside a form XObject (§8.7.3.1).

use crate::{PageRenderer, RenderConfig, RenderRequest};
use std::sync::Arc;

/// Chrome draws text filled with a gradient as the gradient painted twice: first under an alpha
/// mask of the whole box inverted by `/TR {1 exch sub}` (a mask of nothing: it paints nothing),
/// then under an alpha mask of the glyphs. In Fixtures/showcase.pdf (the cover subtitle, "A tour
/// of the page, glyph by glyph.") CoreGraphics gets the first pass wrong in Chrome's nested
/// groups and paints most of it as a solid bar over the text; PDFKit, Preview and Quick Look
/// show the bar, and a PDFKit rewrite that redraws the page (pages inserted into a new
/// `PDFDocument`, burnt-in annotations) writes it into the file as plain content. This page is
/// the construct on its own, which CoreGraphics draws right too: the gradient shows only where
/// the second mask lets it.
#[test]
fn an_alpha_mask_inverted_by_its_transfer_function_masks_everything_out() {
    // The "gradient" is plain red; the second mask is a 20 × 20 square at (40, 40).
    let content = "/Inverted gs 1 0 0 rg 0 0 100 100 re f /Square gs 1 0 0 rg 0 0 100 100 re f";
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_string(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R /Resources << /ExtGState << /Inverted 5 0 R /Square 6 0 R >> >> >>"
            .to_string(),
        format!("<< /Length {} >>\nstream\n{content}\nendstream", content.len()),
        "<< /Type /ExtGState /SMask << /Type /Mask /S /Alpha /G 7 0 R /TR 9 0 R >> >>".to_string(),
        "<< /Type /ExtGState /SMask << /Type /Mask /S /Alpha /G 8 0 R >> >>".to_string(),
        group("0 0 0 rg 0 0 100 100 re f"),
        group("0 0 0 rg 40 40 20 20 re f"),
        "<< /FunctionType 4 /Domain [0 1] /Range [0 1] /Length 12 >>\nstream\n{1 exch sub}\nendstream".to_string(),
    ];
    let page = PageRenderer::new(Arc::new(pdf(&objects)), RenderConfig::default()).render(RenderRequest { scale: 1.0, ..Default::default() });
    assert!(page.error.is_none(), "{:?}", page.error);
    let at = |x: u32, y: u32| {
        let i = usize::try_from((y * page.width + x) * 4).unwrap_or(usize::MAX);
        page.rgba.get(i..i + 3).map(<[u8]>::to_vec)
    };
    // Top-left origin in the raster: the square covers rows and columns 40..60.
    assert_eq!(at(50, 50), Some(vec![255, 0, 0]), "red where the glyph mask is");
    for (x, y) in [(10, 10), (90, 10), (10, 90), (90, 90), (50, 20), (20, 50)] {
        assert_eq!(at(x, y), Some(vec![255, 255, 255]), "nothing painted at ({x}, {y}), outside the glyph mask");
    }
}

/// A pattern's matrix maps pattern space to the default space of the content stream it is used
/// in; in a form XObject, the form's space as the form is painted, not the CTM at the fill
/// (ISO 32000-2 §8.7.3.1). Chrome's page backgrounds are full-page tiling patterns used in the
/// page's form after a `4.166667 0 0 4.166667 0 0 cm`: drawn in the form's space one tile covers
/// the page. CoreGraphics scales the tile by that `cm` as well (one cell 4.17 times too large),
/// so PDFKit shows only a corner of the cover's radial gradients.
///
/// Here the form is painted at scale 2 and fills with a scale 5 `cm`: cells repeat every 10
/// units of form space, 20 px on the page, each red in its lower-left 10 × 10 px.
#[test]
fn a_tiling_pattern_used_in_a_form_tiles_in_the_form_space() {
    let page = "q 2 0 0 2 0 0 cm /F Do Q";
    let form = "q 5 0 0 5 0 0 cm /Pattern cs /P scn 0 0 10 10 re f Q";
    let cell = "1 0 0 rg 0 0 5 5 re f";
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_string(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R /Resources << /XObject << /F 5 0 R >> >> >>".to_string(),
        format!("<< /Length {} >>\nstream\n{page}\nendstream", page.len()),
        format!(
            "<< /Type /XObject /Subtype /Form /BBox [0 0 50 50] /Resources << /Pattern << /P 6 0 R >> >> /Length {} >>\nstream\n{form}\nendstream",
            form.len()
        ),
        format!(
            "<< /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 10 10] /XStep 10 /YStep 10 /Resources << >> /Length {} >>\nstream\n{cell}\nendstream",
            cell.len()
        ),
    ];
    let page = PageRenderer::new(Arc::new(pdf(&objects)), RenderConfig::default()).render(RenderRequest { scale: 1.0, ..Default::default() });
    assert!(page.error.is_none(), "{:?}", page.error);
    // (x, y) from the bottom-left corner, as on the page.
    let at = |x: u32, y: u32| {
        let i = usize::try_from(((page.height - 1 - y) * page.width + x) * 4).unwrap_or(usize::MAX);
        page.rgba.get(i..i + 3).map(<[u8]>::to_vec)
    };
    for (x, y) in [(5, 5), (25, 5), (45, 25), (65, 65), (85, 85)] {
        assert_eq!(at(x, y), Some(vec![255, 0, 0]), "a cell's red square at ({x}, {y})");
    }
    for (x, y) in [(15, 5), (5, 15), (35, 35), (55, 75)] {
        assert_eq!(at(x, y), Some(vec![255, 255, 255]), "between the red squares at ({x}, {y})");
    }
}

fn group(content: &str) -> String {
    format!(
        "<< /Type /XObject /Subtype /Form /BBox [0 0 100 100] /Group << /Type /Group /S /Transparency /I true >> /Length {} >>\nstream\n{content}\nendstream",
        content.len()
    )
}

/// A classic-xref PDF of `objects`, numbered from 1.
fn pdf(objects: &[String]) -> Vec<u8> {
    let mut out = b"%PDF-1.7\n".to_vec();
    let mut offsets = Vec::new();
    for (i, body) in objects.iter().enumerate() {
        offsets.push(out.len());
        out.extend_from_slice(format!("{} 0 obj\n{body}\nendobj\n", i + 1).as_bytes());
    }
    let xref = out.len();
    out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes());
    for o in offsets {
        out.extend_from_slice(format!("{o:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(format!("trailer << /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n", objects.len() + 1).as_bytes());
    out
}
