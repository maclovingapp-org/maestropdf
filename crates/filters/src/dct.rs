//! JPEG encoding for `DCTDecode` (ISO 32000-2 §7.4.8), written from ITU-T T.81 | ISO/IEC 10918-1:
//! the forward DCT (A.3.3), quantization with the Annex K tables scaled to a quality as the
//! Independent JPEG Group's tools scale them (so a quality means what it does elsewhere), Huffman
//! coding (F.1.2) with tables made for the image (K.2) instead of the example tables of K.3, and
//! either one sequential scan (baseline, SOF0, which every reader takes) or, when asked and smaller,
//! progressive scans by spectral selection (G.1.2.1, SOF2, PDF 1.3 and later). Colour is converted to YCbCr as JFIF
//! does it and, below quality 90 unless told otherwise, the chroma is sampled at half the
//! resolution each way (4:2:0), as most JPEG writers do.
//!
//! The stream has no JFIF or Adobe marker: `DCTDecode` reads three components without one as
//! YCbCr, which is what they are.
//!
//! Compared with the `image` crate's encoder this tree used before (the same tables at the same
//! quality, the example Huffman tables, no chroma subsampling), the tables made for the image save
//! 5 to 10 % on their own, losing nothing, and subsampling a third or more of a colour photo.

use crate::FilterError;

/// The widest and tallest image a JPEG frame can describe (B.2.2).
pub const MAX_DCT_SIDE: u32 = 65_535;

/// How [`encode_dct`] codes an image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DctOptions {
    /// 1 to 100, scaling the Annex K tables as the IJG's tools do (50 is the tables as printed).
    pub quality: u8,
    /// Also try progressive scans (spectral selection), keeping whichever coding is smallest:
    /// usually 5 to 12 % smaller than baseline. Needs a reader of PDF 1.3 or later.
    pub progressive: bool,
    /// Sample a colour image's chroma at half the resolution each way (4:2:0).
    pub subsample_chroma: bool,
}

impl DctOptions {
    /// Baseline at `quality`, the chroma subsampled below quality 90.
    pub fn new(quality: u8) -> Self {
        DctOptions { quality: quality.clamp(1, 100), progressive: false, subsample_chroma: quality < 90 }
    }
}

/// The order coefficients are coded in (Figure A.6): the natural (row-major) index of each.
const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50,
    43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// Table K.1, luminance, in natural order.
const LUMA: [u16; 64] = [
    16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62, 18, 22, 37, 56,
    68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
];

/// Table K.2, chrominance, in natural order.
const CHROMA: [u16; 64] = [
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
];

/// `table` scaled to `quality` as the IJG's `jpeg_quality_scaling` does, in natural order, each
/// step from 1 to 255 (8-bit tables, which baseline requires).
fn scaled(table: &[u16; 64], quality: u8) -> [u16; 64] {
    let q = u32::from(quality.clamp(1, 100));
    let scale = if q < 50 { 5000 / q } else { 200 - q * 2 };
    table.map(|v| ((u32::from(v) * scale + 50) / 100).clamp(1, 255) as u16)
}

/// One component as it is coded: its sampling factors, quantization table and the quantized
/// coefficients of each block, in zigzag order, over the whole MCU grid (`grid_w` × `grid_h`
/// blocks), of which the first `blocks_w` × `blocks_h` hold the component's own samples (A.2.4).
struct Component {
    h: usize,
    v: usize,
    table: usize,
    grid_w: usize,
    blocks_w: usize,
    blocks_h: usize,
    blocks: Vec<[i16; 64]>,
}

impl Component {
    fn block(&self, x: usize, y: usize) -> Option<&[i16; 64]> {
        self.blocks.get(y.checked_mul(self.grid_w)?.checked_add(x)?)
    }
}

/// `w` × `h` pixels of `n` 8-bit components (1, grey, or 3, RGB), row by row, as a JPEG.
///
/// Errors: another number of components, no pixels, a side past [`MAX_DCT_SIDE`], or fewer
/// samples than the size needs ([`FilterError::Unsupported`]).
pub fn encode_dct(px: &[u8], n: usize, w: u32, h: u32, options: &DctOptions) -> Result<Vec<u8>, FilterError> {
    let frame = Frame::new(px, n, w, h, options)?;
    if !options.progressive {
        return Ok(frame.write(None));
    }
    // Which bands code smallest depends on the picture: the smallest of a few, or baseline.
    let mut best = frame.write(None);
    for script in SCRIPTS {
        let coded = frame.write(Some(script));
        if coded.len() < best.len() {
            best = coded;
        }
    }
    Ok(best)
}

/// A progressive script after the DC scan: the bands (first and last coefficient, in zigzag
/// order) of luminance's AC scans, then of each chroma component's.
type Script = (&'static [(usize, usize)], &'static [(usize, usize)]);

/// The scripts [`encode_dct`] tries. The lowest two frequencies, which most blocks have, coded
/// apart from the rest, which many blocks end before, so that a run of blocks with none of them
/// codes as one symbol (G.1.2.2); the same with a wider first band of luminance; one band each.
const SCRIPTS: [Script; 3] = [(&[(1, 2), (3, 63)], &[(1, 2), (3, 63)]), (&[(1, 5), (6, 63)], &[(1, 63)]), (&[(1, 63)], &[(1, 63)])];

/// An image transformed and quantized, ready to be coded in either mode.
struct Frame {
    components: Vec<Component>,
    tables: [[u16; 64]; 2],
    mcus: (usize, usize),
    w: u16,
    h: u16,
}

impl Frame {
    fn new(px: &[u8], n: usize, w: u32, h: u32, options: &DctOptions) -> Result<Frame, FilterError> {
        let unsupported = || FilterError::Unsupported(format!("DCT encoding of {w} × {h} pixels of {n} components ({} bytes)", px.len()));
        if !matches!(n, 1 | 3) || w == 0 || h == 0 || w > MAX_DCT_SIDE || h > MAX_DCT_SIDE {
            return Err(unsupported());
        }
        let (wu, hu) = (w as usize, h as usize);
        let samples = wu.checked_mul(hu).and_then(|p| p.checked_mul(n)).ok_or_else(unsupported)?;
        let px = px.get(..samples).ok_or_else(unsupported)?;
        let quality = options.quality.clamp(1, 100);
        let tables = [scaled(&LUMA, quality), scaled(&CHROMA, quality)];
        let sub = n == 3 && options.subsample_chroma;
        let (hmax, vmax) = if sub { (2, 2) } else { (1, 1) };
        let (mcus_w, mcus_h) = (wu.div_ceil(8 * hmax), hu.div_ceil(8 * vmax));
        let components = planes(px, n, wu, hu)
            .into_iter()
            .enumerate()
            .map(|(i, plane)| {
                let (hs, vs) = if i == 0 { (hmax, vmax) } else { (1, 1) };
                // Chroma subsampled: half the samples each way, each the mean of four.
                let (plane, pw, ph) = if i > 0 && sub { halved(&plane, wu, hu) } else { (plane, wu, hu) };
                let (grid_w, grid_h) = (mcus_w * hs, mcus_h * vs);
                let table = usize::from(i > 0);
                let q = tables.get(table).copied().unwrap_or([1; 64]);
                Component {
                    h: hs,
                    v: vs,
                    table,
                    grid_w,
                    blocks_w: pw.div_ceil(8),
                    blocks_h: ph.div_ceil(8),
                    blocks: transformed(&plane, pw, ph, grid_w, grid_h, &q),
                }
            })
            .collect();
        Ok(Frame { components, tables, mcus: (mcus_w, mcus_h), w: w as u16, h: h as u16 })
    }

    /// The JPEG: baseline, or progressive by `script`.
    fn write(&self, script: Option<Script>) -> Vec<u8> {
        let components = &self.components;
        let n = components.len();
        let mut out = Vec::with_capacity(1024);
        out.extend_from_slice(&[0xFF, 0xD8]);
        // DQT: the tables the components use, in zigzag order.
        let used = if n == 1 { 1 } else { 2 };
        let mut dqt = Vec::with_capacity(65 * used);
        for (i, t) in self.tables.iter().take(used).enumerate() {
            dqt.push(i as u8);
            dqt.extend(ZIGZAG.iter().map(|&k| t.get(k).copied().unwrap_or(1) as u8));
        }
        marker(&mut out, 0xDB, &dqt);
        // SOF0 or SOF2.
        let mut sof = Vec::with_capacity(6 + 3 * n);
        sof.push(8);
        sof.extend_from_slice(&self.h.to_be_bytes());
        sof.extend_from_slice(&self.w.to_be_bytes());
        sof.push(n as u8);
        for (i, c) in components.iter().enumerate() {
            sof.extend_from_slice(&[i as u8 + 1, ((c.h as u8) << 4) | c.v as u8, c.table as u8]);
        }
        marker(&mut out, if script.is_some() { 0xC2 } else { 0xC0 }, &sof);
        let all: Vec<usize> = (0..n).collect();
        match script {
            Some((luma, chroma)) => {
                scan(&mut out, components, &all, 0, 0, self.mcus);
                for &(ss, se) in luma {
                    scan(&mut out, components, &[0], ss, se, self.mcus);
                }
                for c in 1..n {
                    for &(ss, se) in chroma {
                        scan(&mut out, components, &[c], ss, se, self.mcus);
                    }
                }
            }
            None => scan(&mut out, components, &all, 0, 63, self.mcus),
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }
}

/// A marker segment: `FF code`, its length, `data`.
fn marker(out: &mut Vec<u8>, code: u8, data: &[u8]) {
    out.extend_from_slice(&[0xFF, code]);
    out.extend_from_slice(&((data.len() + 2) as u16).to_be_bytes());
    out.extend_from_slice(data);
}

/// The component planes, `w` × `h` each: grey as it is, or RGB as Y, Cb and Cr (JFIF's full-range
/// conversion, rounded).
fn planes(px: &[u8], n: usize, w: usize, h: usize) -> Vec<Vec<u8>> {
    if n == 1 {
        return vec![px.to_vec()];
    }
    let count = w * h;
    let (mut y, mut cb, mut cr) = (Vec::with_capacity(count), Vec::with_capacity(count), Vec::with_capacity(count));
    for &[r, g, b] in px.as_chunks::<3>().0 {
        let (r, g, b) = (f32::from(r), f32::from(g), f32::from(b));
        y.push((0.299 * r + 0.587 * g + 0.114 * b).round().clamp(0.0, 255.0) as u8);
        cb.push((-0.168_736 * r - 0.331_264 * g + 0.5 * b + 128.0).round().clamp(0.0, 255.0) as u8);
        cr.push((0.5 * r - 0.418_688 * g - 0.081_312 * b + 128.0).round().clamp(0.0, 255.0) as u8);
    }
    vec![y, cb, cr]
}

/// `plane` (`w` × `h`) at half the resolution each way, each sample the rounded mean of the two by
/// two it covers (an odd last row or column counted twice).
fn halved(plane: &[u8], w: usize, h: usize) -> (Vec<u8>, usize, usize) {
    let (hw, hh) = (w.div_ceil(2), h.div_ceil(2));
    let at = |x: usize, y: usize| u32::from(plane.get(y.min(h - 1) * w + x.min(w - 1)).copied().unwrap_or(0));
    let mut out = Vec::with_capacity(hw * hh);
    for y in 0..hh {
        for x in 0..hw {
            let sum = at(2 * x, 2 * y) + at(2 * x + 1, 2 * y) + at(2 * x, 2 * y + 1) + at(2 * x + 1, 2 * y + 1);
            out.push(((sum + 2) / 4) as u8);
        }
    }
    (out, hw, hh)
}

/// The DCT basis, `BASIS[u][x]` = C(u)/2 · cos((2x + 1)uπ/16) (A.3.3).
fn basis() -> [[f32; 8]; 8] {
    let mut b = [[0.0; 8]; 8];
    for (u, row) in b.iter_mut().enumerate() {
        let c = if u == 0 { std::f64::consts::FRAC_1_SQRT_2 } else { 1.0 };
        for (x, v) in row.iter_mut().enumerate() {
            *v = (c / 2.0 * ((2 * x + 1) as f64 * u as f64 * std::f64::consts::PI / 16.0).cos()) as f32;
        }
    }
    b
}

/// Every block of the `grid_w` × `grid_h` grid over `plane` (`w` × `h`), transformed and
/// quantized with `q` (natural order), in zigzag order. Past the plane's edge its last column and
/// row are repeated, which costs fewer bits than black and is cut off on decoding.
fn transformed(plane: &[u8], w: usize, h: usize, grid_w: usize, grid_h: usize, q: &[u16; 64]) -> Vec<[i16; 64]> {
    let basis = basis();
    let mut out = Vec::with_capacity(grid_w * grid_h);
    let mut f = [[0f32; 8]; 8];
    for by in 0..grid_h {
        for bx in 0..grid_w {
            for (y, row) in f.iter_mut().enumerate() {
                let sy = (by * 8 + y).min(h - 1);
                let line = plane.get(sy * w..sy * w + w).unwrap_or_default();
                for (x, v) in row.iter_mut().enumerate() {
                    *v = f32::from(line.get((bx * 8 + x).min(w - 1)).copied().unwrap_or(128)) - 128.0;
                }
            }
            out.push(quantized(&fdct(&f, &basis), q));
        }
    }
    out
}

/// The 2-D forward DCT of `f`, row by row then column by column: `F = B · f · Bᵀ`.
fn fdct(f: &[[f32; 8]; 8], b: &[[f32; 8]; 8]) -> [[f32; 8]; 8] {
    let mut rows = [[0f32; 8]; 8];
    for (y, out) in rows.iter_mut().enumerate() {
        for (u, o) in out.iter_mut().enumerate() {
            *o = (0..8).map(|x| f[y][x] * b[u][x]).sum();
        }
    }
    let mut c = [[0f32; 8]; 8];
    for (v, out) in c.iter_mut().enumerate() {
        for (u, o) in out.iter_mut().enumerate() {
            *o = (0..8).map(|y| rows[y][u] * b[v][y]).sum();
        }
    }
    c
}

/// `c` divided by `q` and rounded (A.3.4), in zigzag order.
fn quantized(c: &[[f32; 8]; 8], q: &[u16; 64]) -> [i16; 64] {
    let mut out = [0i16; 64];
    for (o, &k) in out.iter_mut().zip(ZIGZAG.iter()) {
        let v = c[k / 8][k % 8] / f32::from(q[k]);
        *o = v.round().clamp(-2047.0, 2047.0) as i16;
    }
    out
}

/// The bits of a coefficient (F.1.2.1): its magnitude category, and the value's low bits as coded
/// (one less, for a negative value).
fn category(v: i32) -> (u8, u32) {
    let n = 32 - v.unsigned_abs().leading_zeros();
    let bits = if v < 0 { (v - 1) as u32 } else { v as u32 };
    (n as u8, bits & ((1u32 << n) - 1))
}

/// Where a scan's symbols go: counted, to make its tables, or written with them.
trait Sink {
    fn symbol(&mut self, table: usize, symbol: u8);
    fn bits(&mut self, value: u32, count: u8);
}

/// Symbol frequencies, a table each.
struct Counts(Vec<[u32; 256]>);

impl Sink for Counts {
    fn symbol(&mut self, table: usize, symbol: u8) {
        if let Some(t) = self.0.get_mut(table) {
            t[usize::from(symbol)] += 1;
        }
    }
    fn bits(&mut self, _: u32, _: u8) {}
}

/// The entropy-coded data, with each table's codes, as (code, length) by symbol.
struct Writer {
    out: Vec<u8>,
    acc: u64,
    count: u32,
    codes: Vec<[(u16, u8); 256]>,
}

impl Writer {
    fn put(&mut self, value: u32, count: u8) {
        if count == 0 {
            return;
        }
        let count = u32::from(count.min(32));
        self.acc = (self.acc << count) | u64::from(value & (u32::MAX >> (32 - count)));
        self.count += count;
        while self.count >= 8 {
            self.count -= 8;
            let byte = (self.acc >> self.count) as u8;
            self.out.push(byte);
            // A 0xFF byte in the data is followed by a 0x00 (B.1.1.5).
            if byte == 0xFF {
                self.out.push(0);
            }
        }
        self.acc &= (1u64 << self.count) - 1;
    }

    /// Pads the last byte with 1 bits (F.1.2.3).
    fn finish(mut self) -> Vec<u8> {
        let pad = (8 - self.count % 8) % 8;
        if pad > 0 {
            self.put((1 << pad) - 1, pad as u8);
        }
        self.out
    }
}

impl Sink for Writer {
    fn symbol(&mut self, table: usize, symbol: u8) {
        let (code, len) = self.codes.get(table).map_or((0, 0), |t| t[usize::from(symbol)]);
        self.put(u32::from(code), len);
    }
    fn bits(&mut self, value: u32, count: u8) {
        self.put(value, count);
    }
}

/// The tables a scan uses: for each component in it, which DC and AC table (of the sink's).
/// A scan of DC alone uses DC tables 0 (luminance) and 1 (chroma); a scan with AC (baseline) adds AC
/// tables 2 and 3; a progressive AC scan, of one component, uses table 0 for its AC.
fn tables_of(c: &Component, dc_only: bool, ac_only: bool) -> (usize, usize) {
    match (dc_only, ac_only) {
        (_, true) => (0, 0),
        _ => (c.table, 2 + c.table),
    }
}

/// Codes one scan of `components` (`which`, by index), coefficients `ss` to `se` in zigzag order,
/// twice: counting its symbols, then, with tables made for those counts, writing its DHT and SOS
/// segments and data to `out`.
fn scan(out: &mut Vec<u8>, components: &[Component], which: &[usize], ss: usize, se: usize, mcus: (usize, usize)) {
    let mut counts = Counts(vec![[0; 256]; 4]);
    code_scan(&mut counts, components, which, ss, se, mcus);
    let tables: Vec<Option<([u8; 16], Vec<u8>)>> = counts.0.iter().map(|f| f.iter().any(|&c| c > 0).then(|| optimal_table(f))).collect();
    // DHT: each table the scan uses, as class (0 DC, 1 AC) and destination.
    let ac_only = ss > 0;
    let mut dht = Vec::new();
    for (i, t) in tables.iter().enumerate() {
        let Some((bits, values)) = t else { continue };
        let (class, id) = if ac_only { (1, 0) } else if i < 2 { (0, i) } else { (1, i - 2) };
        dht.push(((class as u8) << 4) | id as u8);
        dht.extend_from_slice(bits);
        dht.extend_from_slice(values);
    }
    marker(out, 0xC4, &dht);
    let mut sos = vec![which.len() as u8];
    for &i in which {
        let Some(c) = components.get(i) else { continue };
        let (dc, ac) = tables_of(c, se == 0, ac_only);
        // A progressive DC scan names no AC table, and an AC scan no DC table (B.2.3).
        let (td, ta) = if ac_only { (0, 0) } else if se == 0 { (dc, 0) } else { (dc, ac.saturating_sub(2)) };
        sos.extend_from_slice(&[i as u8 + 1, ((td as u8) << 4) | ta as u8]);
    }
    sos.extend_from_slice(&[ss as u8, se as u8, 0]);
    marker(out, 0xDA, &sos);
    let codes = tables
        .iter()
        .map(|t| {
            let mut codes = [(0u16, 0u8); 256];
            if let Some((bits, values)) = t {
                assign_codes(bits, values, &mut codes);
            }
            codes
        })
        .collect();
    let mut writer = Writer { out: Vec::new(), acc: 0, count: 0, codes };
    code_scan(&mut writer, components, which, ss, se, mcus);
    out.extend_from_slice(&writer.finish());
}

/// The symbols and bits of a scan (F.1.2, and G.1.2.2 for a progressive AC scan, here with no
/// successive approximation), into `sink`. A scan of several components is interleaved, MCU by
/// MCU; a scan of one goes over that component's own blocks, row by row (A.2.2, A.2.3).
fn code_scan(sink: &mut dyn Sink, components: &[Component], which: &[usize], ss: usize, se: usize, (mcus_w, mcus_h): (usize, usize)) {
    let mut pred = [0i32; 4];
    let mut eobrun = 0u32;
    let dc_only = se == 0;
    let ac_only = ss > 0;
    let mut code_block = |sink: &mut dyn Sink, c: &Component, slot: usize, block: &[i16; 64]| {
        let (dc_table, ac_table) = tables_of(c, dc_only, ac_only);
        if ss == 0 {
            let dc = i32::from(block[0]);
            let p = pred.get_mut(slot).map_or(0, |p| std::mem::replace(p, dc));
            let (n, bits) = category(dc - p);
            sink.symbol(dc_table, n);
            sink.bits(bits, n);
        }
        if dc_only {
            return;
        }
        let first = ss.max(1);
        let mut run = 0u8;
        for &v in block.get(first..=se).unwrap_or_default() {
            if v == 0 {
                run += 1;
                continue;
            }
            if eobrun > 0 {
                flush_eobrun(sink, ac_table, &mut eobrun);
            }
            while run > 15 {
                sink.symbol(ac_table, 0xF0);
                run -= 16;
            }
            let (n, bits) = category(i32::from(v));
            sink.symbol(ac_table, (run << 4) | n);
            sink.bits(bits, n);
            run = 0;
        }
        if run > 0 {
            if ac_only {
                // Blocks that end early are counted, and coded as one run (G.1.2.2).
                eobrun += 1;
                if eobrun == 0x7FFF {
                    flush_eobrun(sink, ac_table, &mut eobrun);
                }
            } else {
                sink.symbol(ac_table, 0x00);
            }
        }
    };
    if let [only] = which {
        let Some(c) = components.get(*only) else { return };
        for y in 0..c.blocks_h {
            for x in 0..c.blocks_w {
                if let Some(b) = c.block(x, y) {
                    code_block(sink, c, *only, b);
                }
            }
        }
    } else {
        for my in 0..mcus_h {
            for mx in 0..mcus_w {
                for &i in which {
                    let Some(c) = components.get(i) else { continue };
                    for v in 0..c.v {
                        for h in 0..c.h {
                            if let Some(b) = c.block(mx * c.h + h, my * c.v + v) {
                                code_block(sink, c, i, b);
                            }
                        }
                    }
                }
            }
        }
    }
    if eobrun > 0 {
        let table = which.first().and_then(|&i| components.get(i)).map_or(0, |c| tables_of(c, dc_only, ac_only).1);
        flush_eobrun(sink, table, &mut eobrun);
    }
}

/// An end-of-band run (G.1.2.2): EOBn, n the run's highest bit, then its bits below that.
fn flush_eobrun(sink: &mut dyn Sink, table: usize, eobrun: &mut u32) {
    let n = 31 - eobrun.leading_zeros();
    sink.symbol(table, (n as u8) << 4);
    sink.bits(*eobrun & ((1 << n) - 1), n as u8);
    *eobrun = 0;
}

/// A Huffman table for symbol frequencies `freq` (K.2, Figures K.1 to K.3): BITS, the number of
/// codes of each length from 1 to 16, and HUFFVAL, the symbols in the order of their codes. A
/// reserved symbol of frequency 1 keeps any code from being all 1 bits.
fn optimal_table(freq: &[u32; 256]) -> ([u8; 16], Vec<u8>) {
    const RESERVED: usize = 256;
    let mut f = [0u64; 257];
    for (d, s) in f.iter_mut().zip(freq.iter()) {
        *d = u64::from(*s);
    }
    f[RESERVED] = 1;
    let mut size = [0usize; 257];
    let mut others = [usize::MAX; 257];
    loop {
        // The two least frequent symbols left, ties to the larger symbol (as Figure K.1 is coded).
        let mut v1 = None;
        for (i, &fi) in f.iter().enumerate() {
            if fi > 0 && v1.is_none_or(|v: usize| fi <= f[v]) {
                v1 = Some(i);
            }
        }
        let Some(v1) = v1 else { break };
        let mut v2 = None;
        for (i, &fi) in f.iter().enumerate() {
            if fi > 0 && i != v1 && v2.is_none_or(|v: usize| fi <= f[v]) {
                v2 = Some(i);
            }
        }
        let Some(v2) = v2 else { break };
        f[v1] += f[v2];
        f[v2] = 0;
        let mut v = v1;
        size[v] += 1;
        while let Some(&next) = others.get(v).filter(|&&n| n != usize::MAX) {
            v = next;
            size[v] += 1;
        }
        others[v] = v2;
        let mut v = v2;
        size[v] += 1;
        while let Some(&next) = others.get(v).filter(|&&n| n != usize::MAX) {
            v = next;
            size[v] += 1;
        }
    }
    // BITS for every length, up to 257 deep, then limited to 16 (Figure K.3).
    let mut bits = [0u32; 258];
    for &s in &size {
        if s > 0 {
            bits[s.min(257)] += 1;
        }
    }
    let mut i = 257;
    while i > 16 {
        while bits[i] > 0 {
            let mut j = i - 2;
            while j > 0 && bits[j] == 0 {
                j -= 1;
            }
            bits[i] -= 2;
            bits[i - 1] += 1;
            bits[j + 1] += 2;
            bits[j] = bits[j].saturating_sub(1);
        }
        i -= 1;
    }
    // The reserved symbol has the longest code: take one code of the longest length away.
    let mut i = 16;
    while i > 0 && bits[i] == 0 {
        i -= 1;
    }
    bits[i] = bits[i].saturating_sub(1);
    // HUFFVAL: by code length, then by symbol (Figure K.4).
    let mut values = Vec::new();
    for len in 1..=257 {
        for (s, &sz) in size.iter().enumerate().take(256) {
            if sz == len {
                values.push(s as u8);
            }
        }
    }
    let mut out = [0u8; 16];
    for (o, b) in out.iter_mut().zip(bits.iter().skip(1)) {
        *o = *b as u8;
    }
    (out, values)
}

/// Each symbol's code and length from BITS and HUFFVAL (C.2, Figures C.1 to C.3).
fn assign_codes(bits: &[u8; 16], values: &[u8], codes: &mut [(u16, u8); 256]) {
    let mut code = 0u16;
    let mut k = 0;
    for (len, &count) in bits.iter().enumerate() {
        for _ in 0..count {
            if let Some(&s) = values.get(k) {
                codes[usize::from(s)] = (code, len as u8 + 1);
            }
            code = code.wrapping_add(1);
            k += 1;
        }
        code = code.wrapping_shl(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode(data: &[u8]) -> (Vec<u8>, usize, usize, bool) {
        use zune_jpeg::zune_core::{bytestream::ZCursor, colorspace::ColorSpace, options::DecoderOptions};
        let mut dec = zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(data), DecoderOptions::default().set_strict_mode(true));
        dec.decode_headers().unwrap();
        let n = usize::from(dec.info().unwrap().components);
        let (w, h) = dec.dimensions().unwrap();
        let out = if n == 3 { ColorSpace::RGB } else { ColorSpace::Luma };
        dec.set_options(DecoderOptions::default().set_strict_mode(true).jpeg_set_out_colorspace(out));
        let progressive = dec.info().unwrap().sof.is_progressive();
        let px = dec.decode().unwrap();
        assert_eq!(px.len(), w * h * n);
        (px, w, h, progressive)
    }

    /// A photo-like picture: smooth gradients, some texture and a few hard edges.
    fn photo(w: usize, h: usize, n: usize) -> Vec<u8> {
        let mut px = Vec::with_capacity(w * h * n);
        for y in 0..h {
            for x in 0..w {
                let t = (((x * 7 + y * 13) ^ (x * y)) % 23) as f32;
                let r = 128.0 + 90.0 * ((x as f32) / 37.0).sin() + t;
                let g = 100.0 + 80.0 * ((y as f32) / 23.0).cos() + if (x / 40 + y / 40) % 2 == 0 { 30.0 } else { -30.0 };
                let b = (x + y) as f32 * 255.0 / (w + h) as f32;
                for v in [r, g, b].iter().take(n) {
                    px.push(v.clamp(0.0, 255.0) as u8);
                }
            }
        }
        px
    }

    fn mean_error(a: &[u8], b: &[u8]) -> f64 {
        a.iter().zip(b).map(|(x, y)| (f64::from(*x) - f64::from(*y)).abs()).sum::<f64>() / a.len() as f64
    }

    #[test]
    fn every_mode_decodes_to_the_picture() {
        // Sizes that end mid-block and mid-MCU, and smaller than a block.
        for (w, h) in [(1, 1), (7, 3), (8, 8), (17, 9), (33, 31), (130, 70)] {
            for n in [1, 3] {
                let px = photo(w, h, n);
                for progressive in [false, true] {
                    for subsample_chroma in [false, true] {
                        let options = DctOptions { quality: 90, progressive, subsample_chroma };
                        let jpeg = encode_dct(&px, n, w as u32, h as u32, &options).unwrap();
                        let (out, dw, dh, p) = decode(&jpeg);
                        assert_eq!((dw, dh), (w, h));
                        assert!(progressive || !p, "baseline unless asked");
                        let e = mean_error(&px, &out);
                        assert!(e < 6.0, "{w}×{h}×{n} {options:?}: mean error {e}");
                    }
                }
            }
        }
    }

    #[test]
    fn every_progressive_script_decodes_to_the_picture() {
        for (w, h) in [(1, 1), (17, 9), (130, 70)] {
            for n in [1, 3] {
                let px = photo(w, h, n);
                for sub in [false, true] {
                    let frame = Frame::new(&px, n, w as u32, h as u32, &DctOptions { quality: 85, progressive: true, subsample_chroma: sub }).unwrap();
                    let baseline = decode(&frame.write(None));
                    for script in SCRIPTS {
                        let (out, dw, dh, p) = decode(&frame.write(Some(script)));
                        assert_eq!((dw, dh, p), (w, h, true));
                        // The same coefficients, so the same pixels as baseline.
                        assert_eq!(out, baseline.0, "{w}×{h}×{n} {script:?}");
                    }
                }
            }
        }
    }

    #[test]
    fn tables_made_for_the_image_beat_the_example_tables_at_the_same_quality() {
        let (w, h) = (640, 480);
        for n in [1, 3] {
            let px = photo(w, h, n);
            for quality in [25, 60, 80, 95] {
                let mut old = Vec::new();
                let ty = if n == 1 { image::ExtendedColorType::L8 } else { image::ExtendedColorType::Rgb8 };
                image::codecs::jpeg::JpegEncoder::new_with_quality(&mut old, quality).encode(&px, w as u32, h as u32, ty).unwrap();
                // Without subsampling the coefficients are the same as the old encoder's: the same
                // picture, in fewer bytes.
                let same = encode_dct(&px, n, w as u32, h as u32, &DctOptions { quality, progressive: false, subsample_chroma: false }).unwrap();
                assert!(same.len() < old.len(), "n={n} q={quality}: {} ≥ {}", same.len(), old.len());
                let (a, ..) = decode(&same);
                let (b, ..) = decode(&old);
                assert!((mean_error(&px, &a) - mean_error(&px, &b)).abs() < 0.2, "n={n} q={quality}");
                let progressive = encode_dct(&px, n, w as u32, h as u32, &DctOptions { progressive: true, ..DctOptions::new(quality) }).unwrap();
                let baseline = encode_dct(&px, n, w as u32, h as u32, &DctOptions::new(quality)).unwrap();
                assert!(baseline.len() <= same.len());
                assert!(progressive.len() < old.len());
            }
        }
    }

    #[test]
    fn a_flat_picture_and_the_extremes_code() {
        for v in [0u8, 255, 128] {
            let px = vec![v; 24 * 24 * 3];
            for quality in [1, 100] {
                for progressive in [false, true] {
                    let jpeg = encode_dct(&px, 3, 24, 24, &DctOptions { progressive, ..DctOptions::new(quality) }).unwrap();
                    let (out, ..) = decode(&jpeg);
                    assert!(mean_error(&px, &out) < 3.0);
                }
            }
        }
        // Noise at quality 100: the largest coefficients and the longest codes.
        let mut seed = 1u32;
        let noise: Vec<u8> = (0..64 * 64)
            .map(|_| {
                seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
                (seed >> 16) as u8
            })
            .collect();
        for progressive in [false, true] {
            let jpeg = encode_dct(&noise, 1, 64, 64, &DctOptions { quality: 100, progressive, subsample_chroma: false }).unwrap();
            let (out, ..) = decode(&jpeg);
            assert!(mean_error(&noise, &out) < 2.0);
        }
    }

    #[test]
    fn bad_sizes_are_refused() {
        assert!(encode_dct(&[0; 3], 3, 2, 1, &DctOptions::new(50)).is_err());
        assert!(encode_dct(&[0; 4], 4, 1, 1, &DctOptions::new(50)).is_err());
        assert!(encode_dct(&[], 1, 0, 1, &DctOptions::new(50)).is_err());
        assert!(encode_dct(&[0; 70_000], 1, 70_000, 1, &DctOptions::new(50)).is_err());
    }

    #[test]
    fn huffman_codes_are_at_most_16_bits_and_never_all_ones() {
        // Frequencies like Fibonacci numbers make the deepest tree there is.
        let mut freq = [0u32; 256];
        let (mut a, mut b) = (1u32, 1u32);
        for f in freq.iter_mut().take(40) {
            *f = a;
            (a, b) = (b, a.saturating_add(b));
        }
        let (bits, values) = optimal_table(&freq);
        assert_eq!(bits.iter().map(|&b| usize::from(b)).sum::<usize>(), values.len());
        assert_eq!(values.len(), 40);
        let mut codes = [(0u16, 0u8); 256];
        assign_codes(&bits, &values, &mut codes);
        for &s in &values {
            let (code, len) = codes[usize::from(s)];
            assert!((1..=16).contains(&len));
            assert_ne!(u32::from(code), (1u32 << len) - 1, "all ones");
        }
        // Kraft: the codes leave room (for the reserved one).
        let kraft: f64 = values.iter().map(|&s| 0.5f64.powi(i32::from(codes[usize::from(s)].1))).sum();
        assert!(kraft < 1.0);
    }
}
