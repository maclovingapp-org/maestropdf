//! Fill & Sign and digital signatures through the bridge.

use std::path::PathBuf;

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

/// A fresh folder per call: tests run in parallel.
fn scratch(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("maestro-signing-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if crc & 1 != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 };
        }
    }
    !crc
}

/// An uncompressed RGBA PNG `w`x`h`: white paper with a dark diagonal stroke of ink.
fn png_with(w: u32, h: u32, ink: bool) -> Vec<u8> {
    let mut raw = Vec::new();
    for y in 0..h {
        raw.push(0u8);
        for x in 0..w {
            let on = ink && (x as i64 - (y * w / h) as i64).abs() < 3;
            raw.extend_from_slice(if on { &[20, 20, 30, 255] } else { &[255, 255, 255, 255] });
        }
    }
    // zlib, stored blocks.
    let mut z = vec![0x78, 0x01];
    let chunks: Vec<&[u8]> = raw.chunks(65_535).collect();
    for (i, c) in chunks.iter().enumerate() {
        z.push(u8::from(i + 1 == chunks.len()));
        let len = c.len() as u16;
        z.extend_from_slice(&len.to_le_bytes());
        z.extend_from_slice(&(!len).to_le_bytes());
        z.extend_from_slice(c);
    }
    let (mut a, mut b) = (1u32, 0u32);
    for &x in &raw {
        a = (a + u32::from(x)) % 65_521;
        b = (b + a) % 65_521;
    }
    z.extend_from_slice(&((b << 16) | a).to_be_bytes());
    let mut out = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    let mut chunk = |kind: &[u8], data: &[u8]| {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let mut body = kind.to_vec();
        body.extend_from_slice(data);
        out.extend_from_slice(&body);
        out.extend_from_slice(&crc32(&body).to_be_bytes());
    };
    let mut ihdr = Vec::new();
    ihdr.extend_from_slice(&w.to_be_bytes());
    ihdr.extend_from_slice(&h.to_be_bytes());
    ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
    chunk(b"IHDR", &ihdr);
    chunk(b"IDAT", &z);
    chunk(b"IEND", &[]);
    out
}

fn png() -> Vec<u8> {
    png_with(60, 20, true)
}

#[test]
fn fill_tools_add_annotations() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let before = doc.annotation_count;
    let look = engine.fill_default_look();
    let after_text = engine.fill_add_text(doc.id, 0, 100.0, 100.0, "Hello".into(), look.clone(), "Tester".into()).unwrap();
    assert_eq!(after_text.annotation_count, before + 1);
    assert!(after_text.dirty);
    let mut bordered = look.clone();
    bordered.border_width = 1.5;
    bordered.border_shape = "circle".into();
    bordered.red = 0.8;
    let s = engine.fill_add_text(doc.id, 0, 140.0, 140.0, "O".into(), bordered, "Tester".into()).unwrap();
    assert_eq!(s.annotation_count, before + 2);
    // Empty text adds nothing.
    let s = engine.fill_add_text(doc.id, 0, 100.0, 100.0, "  ".into(), look.clone(), "Tester".into()).unwrap();
    assert_eq!(s.annotation_count, before + 2);
    for (i, mark) in ["check", "cross", "dot", "line"].into_iter().enumerate() {
        let s = engine.fill_add_mark(doc.id, 0, 200.0, 200.0 + i as f64 * 20.0, mark.into(), "Tester".into()).unwrap();
        assert_eq!(s.annotation_count, before + 3 + i as u32);
    }
    assert!(engine.fill_add_mark(doc.id, 0, 1.0, 1.0, "star".into(), String::new()).is_err());
    assert!(engine.fill_add_mark(doc.id, 999, 1.0, 1.0, "dot".into(), String::new()).is_err());
    // Today in the default format is plain digits, so it can be written.
    let today = engine.fill_today_text().unwrap();
    assert!(!today.is_empty());
    let s = engine.fill_add_date(doc.id, 0, 300.0, 300.0, look, "Tester".into()).unwrap();
    assert_eq!(s.annotation_count, before + 7);
    let undone = engine.undo(doc.id).unwrap();
    assert_eq!(undone.annotation_count, before + 6);
}

#[test]
fn signatures_and_initials_are_placed_from_strokes_text_or_images() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let before = doc.annotation_count;
    let strokes = vec![vec![0.1, 0.1, 0.3, 0.2, 0.5, 0.1], vec![0.6, 0.15, 0.9, 0.2]];
    let s = engine.fill_place_signature(doc.id, 0, 100.0, 400.0, false, strokes, String::new(), None, "T".into()).unwrap();
    assert_eq!(s.annotation_count, before + 1);
    let s = engine.fill_place_signature(doc.id, 0, 100.0, 450.0, true, Vec::new(), "AL".into(), None, "T".into()).unwrap();
    assert_eq!(s.annotation_count, before + 2);
    let image = engine.fill_import_signature_image(png()).unwrap();
    assert_eq!((image.width, image.height), (60, 20));
    let rect = engine.fill_image_signature_rect(doc.id, 0, 100.0, 500.0, 300, 100, false).unwrap();
    assert_eq!(rect.len(), 4);
    assert!(rect[2] > rect[0] && rect[3] > rect[1]);
    assert!((rect[2] - rect[0] - 96.0).abs() < 0.5, "32 pt tall at 3:1 is 96 pt wide: {rect:?}");
    let s = engine.fill_place_signature(doc.id, 0, 100.0, 500.0, false, Vec::new(), String::new(), Some(image.png), "T".into()).unwrap();
    assert_eq!(s.annotation_count, before + 3);
    // Nothing to draw is an error, not a crash.
    assert!(engine.fill_place_signature(doc.id, 0, 1.0, 1.0, false, vec![vec![]], String::new(), None, String::new()).is_err());
    assert!(engine.fill_import_signature_image(b"not an image".to_vec()).is_err());
    let outline = engine.fill_script_outline("Ada".into());
    assert!(!outline.contours.is_empty());
    assert!(outline.right > outline.left);
    assert!(engine.fill_script_outline(String::new()).contours.is_empty());
}

#[test]
fn signature_photos_are_framed_and_cleaned() {
    let engine = Engine::new();
    assert!(engine.fill_open_signature_photo(b"nope".to_vec()).is_err());
    let scan = engine.fill_open_signature_photo(png_with(200, 80, true)).unwrap();
    let frame = scan.auto_frame().unwrap();
    assert!(frame.width >= 1 && frame.height >= 1);
    let thumb = scan.thumbnail(64).unwrap();
    assert_eq!(thumb.rgba.len(), (thumb.width * thumb.height * 4) as usize);
    let cleaned = scan.scan(frame, 50, true).unwrap();
    assert!(cleaned.width > 0 && !cleaned.png.is_empty());
    let turned = scan.turn(true, frame).unwrap();
    assert_eq!(scan.size().unwrap(), vec![80, 200]);
    assert!(turned.width >= 1);
    // Blank paper has no ink.
    let blank = engine.fill_open_signature_photo(png_with(200, 80, false)).unwrap();
    let f = blank.clamp(blank.auto_frame().unwrap()).unwrap();
    assert!(blank.scan(f, 50, true).is_err());
}

#[test]
fn a_new_digital_id_signs_and_the_signature_validates_once_trusted() {
    let engine = Engine::new();
    let dir = scratch("sign");
    let c = engine.fill_constants();
    let p256 = c.key_algorithms.iter().position(|k| k.contains("P-256")).unwrap() as u32;
    // Validation first.
    let short = engine.digital_id_create("Grace Hopper".into(), String::new(), String::new(), String::new(), "US".into(), p256, "short".into(), "short".into(), dir.to_string_lossy().into_owned());
    assert!(short.is_err());
    let mismatch = engine.digital_id_create("Grace Hopper".into(), String::new(), String::new(), String::new(), String::new(), p256, "secret12".into(), "secret13".into(), dir.to_string_lossy().into_owned());
    assert!(mismatch.is_err());
    let entry = engine
        .digital_id_create("Grace Hopper".into(), "Navy".into(), "USN".into(), "grace@example.com".into(), "US".into(), p256, "secret12".into(), "secret12".into(), dir.to_string_lossy().into_owned())
        .unwrap();
    assert_eq!(entry.name, "Grace Hopper");
    assert!(entry.path.ends_with("Grace Hopper.p12"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&entry.path).unwrap().permissions().mode() & 0o077, 0);
    }
    // A second one with the same name takes the next file name.
    let again = engine
        .digital_id_create("Grace Hopper".into(), String::new(), String::new(), String::new(), String::new(), p256, "secret12".into(), "secret12".into(), dir.to_string_lossy().into_owned())
        .unwrap();
    assert!(again.path.ends_with("Grace Hopper 2.p12"));
    assert!(engine.digital_id_import(entry.path.clone(), "wrong-pass".into()).is_err());
    assert_eq!(engine.digital_id_import(entry.path.clone(), "secret12".into()).unwrap().name, "Grace Hopper");

    let doc = engine.open_file(fixture(), None).unwrap();
    assert!(engine.signature_banner(doc.id).unwrap().is_none());
    let mut req = engine.sign_default_request();
    req.id_path = entry.path.clone();
    req.password = "wrong-pass".into();
    req.rect = Some(vec![72.0, 72.0, 272.0, 132.0]);
    req.reason = "Approved".into();
    req.show_reason = true;
    let out = dir.join("showcase_signed.pdf").to_string_lossy().into_owned();
    assert!(engine.sign_document(doc.id, req.clone(), out.clone()).is_err(), "a wrong password refuses");
    let lines = engine.sign_preview_lines(req.clone(), "Grace Hopper".into(), engine.signature_signing_date().unwrap());
    assert!(lines.iter().any(|l| l == "Grace Hopper"));
    assert!(lines.iter().any(|l| l.ends_with("Approved")));
    req.password = "secret12".into();
    req.graphic = "typed".into();
    req.graphic_text = "Grace".into();
    let signed = engine.sign_document(doc.id, req, out.clone()).unwrap();
    assert!(!signed.dirty);
    assert_eq!(signed.name, "showcase_signed.pdf");
    assert!(std::fs::metadata(&out).unwrap().len() > 0);
    let sigs = engine.signature_list(doc.id).unwrap();
    let mine = sigs.iter().find(|s| s.signed).unwrap();
    assert_eq!(mine.signer.as_deref(), Some("Grace Hopper"));
    assert_eq!(format!("{:?}", mine.status), "Unknown", "self-signed is not trusted yet");
    assert_eq!(mine.reason.as_deref(), Some("Approved"));
    let widget = mine.widget.clone().expect("a visible signature has a widget");
    assert!((widget[0] - 72.0).abs() < 1.0 && (widget[2] - 272.0).abs() < 1.0, "{widget:?}");
    assert_eq!(mine.summary, "Signature validity is unknown");
    assert_eq!(format!("{:?}", engine.signature_banner(doc.id).unwrap().unwrap().kind), "Problems");
    let cert = mine.certificate.clone().unwrap();
    assert!(cert.self_signed);
    assert!(engine.signature_certificate_pem(cert.der.clone()).unwrap().starts_with("-----BEGIN CERTIFICATE-----"));
    engine.signature_trust_certificate(cert.der.clone()).unwrap();
    assert_eq!(engine.signature_trusted_certificates().unwrap().len(), 1);
    let sigs = engine.signature_list(doc.id).unwrap();
    assert_eq!(format!("{:?}", sigs.iter().find(|s| s.signed).unwrap().status), "Valid");
    let banner = engine.signature_banner(doc.id).unwrap().unwrap();
    assert_eq!(banner.message, "Signed and all signatures are valid.");
    // Revalidating with no trust goes back to unknown.
    engine.signature_set_trusted_certificates(Vec::new()).unwrap();
    assert_eq!(format!("{:?}", engine.signature_list(doc.id).unwrap().iter().find(|s| s.signed).unwrap().status), "Unknown");
    // The signed version opens as its own document.
    let len = engine.signature_list(doc.id).unwrap().iter().find(|s| s.signed).unwrap().signed_len;
    let version = engine.signature_open_signed_version(doc.id, len).unwrap();
    assert_ne!(version.id, doc.id);
    assert!(version.name.ends_with("(signed version).pdf"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn certifying_invisibly_heads_the_bar_once_trusted() {
    let engine = Engine::new();
    let dir = scratch("certify");
    let p256 = engine.fill_constants().key_algorithms.iter().position(|k| k.contains("P-256")).unwrap() as u32;
    let entry = engine
        .digital_id_create("Ada Lovelace".into(), String::new(), "Analytical".into(), String::new(), String::new(), p256, "secret12".into(), "secret12".into(), dir.to_string_lossy().into_owned())
        .unwrap();
    let doc = engine.open_file(fixture(), None).unwrap();
    let mut req = engine.sign_default_request();
    req.id_path = entry.path;
    req.password = "secret12".into();
    req.certify = Some(2);
    let out = dir.join("certified.pdf").to_string_lossy().into_owned();
    engine.sign_document(doc.id, req, out).unwrap();
    let cert = engine.signature_list(doc.id).unwrap().into_iter().find(|s| s.signed).unwrap();
    assert_eq!(cert.certify, Some(2));
    engine.signature_trust_certificate(cert.certificate.unwrap().der).unwrap();
    let banner = engine.signature_banner(doc.id).unwrap().unwrap();
    assert_eq!(format!("{:?}", banner.kind), "Certified");
    assert!(banner.message.starts_with("Certified by Ada Lovelace, Analytical"), "{}", banner.message);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn selected_fill_text_is_restyled_in_one_undo_step() {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    let look = engine.fill_default_look();
    engine.fill_add_text(doc.id, 0, 120.0, 120.0, "Restyle me".into(), look.clone(), "Tester".into()).unwrap();
    let index = engine.fill_newest_annotation(doc.id, 0).unwrap().expect("the text just added");
    let was = engine.fill_text_look_of(doc.id, 0, index).unwrap().expect("typed Fill & Sign text");
    assert!((was.size - 10.0).abs() < 0.01, "{was:?}");
    assert_eq!(was.border_width, 0.0);
    assert_eq!(was.border_shape, "rectangle");

    // Nothing changed: no edit, so the undo step is still the text's.
    let s = engine.fill_restyle_text(doc.id, 0, index, was.clone()).unwrap();
    assert_eq!(s.undo_label.as_deref(), engine.summary(doc.id).unwrap().undo_label.as_deref());
    let label_before = s.undo_label.clone();

    // Colour, size and an oval border at once: one undo step.
    let mut next = was.clone();
    next.red = 0.89;
    next.green = 0.13;
    next.blue = 0.13;
    next.size = 18.0;
    next.border_width = 1.5;
    next.border_color = Some(vec![0.0, 0.47, 0.84]);
    next.border_shape = "oval".into();
    let s = engine.fill_restyle_text(doc.id, 0, index, next).unwrap();
    assert_ne!(s.undo_label, label_before);
    let now = engine.fill_text_look_of(doc.id, 0, index).unwrap().unwrap();
    assert!((now.red - 0.89).abs() < 0.01 && (now.green - 0.13).abs() < 0.01, "{now:?}");
    assert!((now.size - 18.0).abs() < 0.01, "{now:?}");
    assert!((now.border_width - 1.5).abs() < 0.01, "{now:?}");
    assert_eq!(now.border_shape, "oval");
    assert!(now.border_color.as_ref().is_some_and(|c| (c[2] - 0.84).abs() < 0.01), "{now:?}");
    let undone = engine.undo(doc.id).unwrap();
    assert_eq!(undone.undo_label, label_before, "one undo takes back every change");
    let undone = engine.fill_text_look_of(doc.id, 0, index).unwrap().unwrap();
    assert!((undone.size - 10.0).abs() < 0.01 && undone.border_width == 0.0 && undone.red == 0.0, "{undone:?}");

    // Border ▸ None takes the shape too.
    let mut circled = undone.clone();
    circled.border_width = 2.0;
    circled.border_shape = "circle".into();
    engine.fill_restyle_text(doc.id, 0, index, circled.clone()).unwrap();
    assert_eq!(engine.fill_text_look_of(doc.id, 0, index).unwrap().unwrap().border_shape, "circle");
    circled.border_width = 0.0;
    engine.fill_restyle_text(doc.id, 0, index, circled).unwrap();
    let plain = engine.fill_text_look_of(doc.id, 0, index).unwrap().unwrap();
    assert_eq!((plain.border_width, plain.border_shape.as_str()), (0.0, "rectangle"));

    // A mark isn't text to restyle.
    engine.fill_add_mark(doc.id, 0, 300.0, 300.0, "check".into(), "Tester".into()).unwrap();
    let mark = engine.fill_newest_annotation(doc.id, 0).unwrap().unwrap();
    assert!(mark > index);
    assert!(engine.fill_text_look_of(doc.id, 0, mark).unwrap().is_none());
    assert!(engine.fill_restyle_text(doc.id, 0, mark, look).is_err());
    assert!(engine.fill_newest_annotation(doc.id, 999).unwrap().is_none());
}
