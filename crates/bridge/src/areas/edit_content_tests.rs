//! Edit a PDF end to end on the showcase: added text and images, paragraphs, objects, links
//! and page marks. Here rather than in `tests/` because the area's records aren't re-exported
//! from the crate root (see the port report).
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use super::*;
use crate::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn open() -> (std::sync::Arc<Engine>, u64) {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    (engine, doc.id)
}

fn temp_file(name: &str, bytes: &[u8]) -> String {
    let dir = std::env::temp_dir().join(format!("maestro-edit-content-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(name);
    std::fs::write(&path, bytes).unwrap();
    path.to_string_lossy().into_owned()
}

/// A 2×2 red PNG, encoded here (stored deflate) so its checksums are right.
fn png() -> Vec<u8> {
    fn crc32(data: &[u8]) -> u32 {
        let mut c = 0xFFFF_FFFFu32;
        for &b in data {
            c ^= u32::from(b);
            for _ in 0..8 {
                c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            }
        }
        !c
    }
    fn chunk(out: &mut Vec<u8>, kind: &[u8], data: &[u8]) {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let mut body = kind.to_vec();
        body.extend_from_slice(data);
        out.extend_from_slice(&body);
        out.extend_from_slice(&crc32(&body).to_be_bytes());
    }
    let raw: Vec<u8> = [0u8, 255, 0, 0, 255, 0, 0, 0, 255, 0, 0, 255, 0, 0].to_vec();
    let (mut a, mut b) = (1u32, 0u32);
    for &x in &raw {
        a = (a + u32::from(x)) % 65521;
        b = (b + a) % 65521;
    }
    let mut z = vec![0x78, 0x01, 0x01];
    z.extend_from_slice(&(raw.len() as u16).to_le_bytes());
    z.extend_from_slice(&(!(raw.len() as u16)).to_le_bytes());
    z.extend_from_slice(&raw);
    z.extend_from_slice(&((b << 16) | a).to_be_bytes());
    let mut out = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    let mut ihdr = Vec::new();
    ihdr.extend_from_slice(&2u32.to_be_bytes());
    ihdr.extend_from_slice(&2u32.to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);
    chunk(&mut out, b"IHDR", &ihdr);
    chunk(&mut out, b"IDAT", &z);
    chunk(&mut out, b"IEND", &[]);
    out
}

#[test]
fn added_text_round_trips_in_view_space() {
    let (engine, id) = open();
    let style = default_added_text_style();
    assert_eq!(style.size, 12.0);
    let rect = EditRect { x0: 72.0, y0: 100.0, x1: 272.0, y1: 114.4 };
    let s = engine.add_text(id, 0, rect, "Hello Maestro  \n".into(), style.clone()).unwrap();
    assert!(s.dirty);
    assert_eq!(s.undo_label.as_deref(), Some("Add text"));
    let items = engine.added_items(id, 0).unwrap();
    let item = items.last().unwrap();
    assert_eq!(item.text.as_deref(), Some("Hello Maestro"), "trailing white space is dropped");
    assert!((item.rect.x0 - 72.0).abs() < 0.01 && (item.rect.y0 - 100.0).abs() < 0.01, "{:?}", item.rect);

    // Restyle and retype.
    let mut bold = style.clone();
    bold.bold = true;
    bold.size = 18.0;
    engine.update_added_text(id, 0, item.index, "Hello again".into(), bold).unwrap();
    let item = engine.added_items(id, 0).unwrap().into_iter().last().unwrap();
    assert_eq!(item.text.as_deref(), Some("Hello again"));
    assert!(item.style.as_ref().unwrap().bold);

    // Move: the top-left follows, the text keeps its height.
    let moved = EditRect { x0: 100.0, y0: 200.0, x1: 300.0, y1: 210.0 };
    engine.move_added(id, 0, item.index, moved).unwrap();
    let after = engine.added_items(id, 0).unwrap().into_iter().last().unwrap();
    assert!((after.rect.x0 - 100.0).abs() < 0.01 && (after.rect.y0 - 200.0).abs() < 0.01, "{:?}", after.rect);
    assert!(((after.rect.y1 - after.rect.y0) - (item.rect.y1 - item.rect.y0)).abs() < 0.01);

    // Emptied text deletes the item.
    let before = engine.added_items(id, 0).unwrap().len();
    engine.update_added_text(id, 0, after.index, "   ".into(), style).unwrap();
    assert_eq!(engine.added_items(id, 0).unwrap().len(), before - 1);
    engine.undo(id).unwrap();
    assert_eq!(engine.added_items(id, 0).unwrap().len(), before);
}

#[test]
fn empty_new_text_adds_nothing_and_undrawable_text_is_named() {
    let (engine, id) = open();
    let rect = EditRect { x0: 72.0, y0: 100.0, x1: 272.0, y1: 114.4 };
    let s = engine.add_text(id, 0, rect, "   ".into(), default_added_text_style()).unwrap();
    assert!(!s.dirty);
    assert_eq!(added_text_undrawable("café".into(), default_added_text_style()), None);
    assert!(added_text_undrawable("日本".into(), default_added_text_style()).is_some());
}

#[test]
fn added_images_turn_flip_and_crop() {
    let (engine, id) = open();
    let path = temp_file("dot.png", &png());
    let rect = EditRect { x0: 100.0, y0: 100.0, x1: 200.0, y1: 150.0 };
    engine.add_image(id, 0, path.clone(), Some(rect)).unwrap();
    let item = engine.added_items(id, 0).unwrap().into_iter().find(|i| i.image.is_some()).unwrap();
    engine.turn_added_image(id, 0, item.index, 1).unwrap();
    let turned = engine.added_items(id, 0).unwrap().into_iter().find(|i| i.index == item.index).unwrap();
    assert_eq!(turned.image.as_ref().unwrap().rotation, 1);
    assert!(((turned.rect.x1 - turned.rect.x0) - 50.0).abs() < 0.01, "the box turns: {:?}", turned.rect);
    engine.flip_added_image(id, 0, item.index, true).unwrap();
    engine.crop_added_image(id, 0, item.index, vec![0.1, 0.0, 0.0, 0.0]).unwrap();
    let img = engine.added_items(id, 0).unwrap().into_iter().find(|i| i.index == item.index).unwrap().image.unwrap();
    assert!(img.flip_h);
    assert!((img.crop[0] - 0.1).abs() < 1e-9);
    assert!(engine.crop_added_image(id, 0, item.index, vec![0.6, 0.0, 0.6, 0.0]).is_err(), "a crop keeps 5%");
    engine.replace_added_image(id, 0, item.index, path).unwrap();
    engine.delete_added(id, 0, item.index).unwrap();
    assert!(engine.added_items(id, 0).unwrap().iter().all(|i| i.image.is_none()));
}

#[test]
fn paragraphs_list_and_edit() {
    let (engine, id) = open();
    let pages = engine.summary(id).unwrap().pages.len() as u32;
    let pg = (0..pages).find(|p| engine.text_blocks(id, *p).unwrap().iter().any(|b| !b.invisible && b.text.len() > 3)).expect("the showcase has text");
    let blocks = engine.text_blocks(id, pg).unwrap();
    let page = &engine.summary(id).unwrap().pages[pg as usize];
    for b in &blocks {
        assert!(b.rect.x0 >= -1.0 && b.rect.x1 <= f64::from(page.width) + 1.0, "{:?}", b.rect);
        assert!(b.rect.y0 >= -1.0 && b.rect.y1 <= f64::from(page.height) + 1.0, "{:?}", b.rect);
    }
    let b = blocks.iter().find(|b| !b.invisible && b.text.len() > 3).unwrap();
    let mut format = plain_block_format();
    format.size = Some(b.size + 2.0);
    let s = engine.edit_text_block(id, pg, b.index, format!("{} edited", b.text), format).unwrap();
    assert!(s.dirty);
    let after = engine.text_blocks(id, pg).unwrap();
    assert!(after.iter().any(|x| x.text.contains("edited")), "{:?}", after.iter().map(|x| &x.text).collect::<Vec<_>>());
    // The background without the paragraph renders.
    let first = &engine.text_blocks(id, pg).unwrap()[0];
    let bg = engine.text_edit_background(id, pg, first.index, 0.5).unwrap();
    assert!(bg.error.is_none() && bg.width > 0 && bg.rgba.len() == (bg.width * bg.height * 4) as usize);
    let _ = engine.page_text_fonts(id, pg).unwrap();
}

#[test]
fn objects_move_and_delete_together() {
    let (engine, id) = open();
    engine.add_text(id, 0, EditRect { x0: 72.0, y0: 600.0, x1: 272.0, y1: 614.4 }, "One".into(), default_added_text_style()).unwrap();
    engine.add_text(id, 0, EditRect { x0: 72.0, y0: 650.0, x1: 272.0, y1: 664.4 }, "Two".into(), default_added_text_style()).unwrap();
    let objects = engine.editable_objects(id, 0).unwrap();
    let added: Vec<EditObjectRef> = objects.iter().filter(|o| o.object.kind == EditableKind::Added).map(|o| o.object).collect();
    assert_eq!(added.len(), 2);
    let before = engine.added_items(id, 0).unwrap();
    engine.move_objects(id, 0, added.clone(), 10.0, 20.0).unwrap();
    let after = engine.added_items(id, 0).unwrap();
    for (a, b) in before.iter().zip(&after) {
        assert!((b.rect.x0 - a.rect.x0 - 10.0).abs() < 0.05 && (b.rect.y0 - a.rect.y0 - 20.0).abs() < 0.05, "{:?} → {:?}", a.rect, b.rect);
    }
    let s = engine.delete_objects(id, 0, added).unwrap();
    assert_eq!(s.undo_label.as_deref(), Some("Delete content"));
    assert!(engine.added_items(id, 0).unwrap().is_empty());
    assert_eq!(max_move_objects(), 1000);
    let _ = engine.page_image_list(id, 0).unwrap();
}

#[test]
fn links_are_created_edited_and_removed() {
    let (engine, id) = open();
    let start = engine.edit_page_links(id, 0).unwrap().len();
    let rect = EditRect { x0: 50.0, y0: 50.0, x1: 150.0, y1: 70.0 };
    assert!(engine.add_link(id, 0, rect, EditLinkTarget::Web { url: "https://".into() }, default_edit_link_appearance()).is_err(), "a web address is needed");
    engine.add_link(id, 0, rect, EditLinkTarget::Web { url: "https://example.org".into() }, default_edit_link_appearance()).unwrap();
    let links = engine.edit_page_links(id, 0).unwrap();
    assert_eq!(links.len(), start + 1);
    let link = links.iter().find(|l| l.target == EditLinkTarget::Web { url: "https://example.org".into() }).unwrap();
    assert!((link.rect.x0 - 50.0).abs() < 0.5 && (link.rect.y0 - 50.0).abs() < 0.5, "{:?}", link.rect);
    let mut look = link.appearance;
    look.visible = true;
    look.width = 2.0;
    engine.set_link(id, 0, link.index, Some(EditLinkTarget::Page { page: 1 }), look).unwrap();
    let edited = engine.edit_page_links(id, 0).unwrap().into_iter().find(|l| l.index == link.index).unwrap();
    assert_eq!(edited.target, EditLinkTarget::Page { page: 1 });
    assert!(edited.appearance.visible);
    engine.delete_link(id, 0, link.index).unwrap();
    assert_eq!(engine.edit_page_links(id, 0).unwrap().len(), start);

    let found = engine.create_links_from_urls(id).unwrap();
    let removed = engine.remove_all_links(id).unwrap();
    assert!(removed.count >= found.count);
    assert_eq!(engine.remove_all_links(id).unwrap().count, 0);
}

#[test]
fn header_footer_watermark_and_background() {
    let (engine, id) = open();
    let pages: Vec<u32> = (0..engine.summary(id).unwrap().pages.len() as u32).collect();
    let mut hf = default_header_footer();
    assert_eq!(hf.text.len(), 6);
    assert_eq!(hf.font_size, 8.0);
    hf.text[5] = "<<Bates Number#6#1##>>".into();
    assert_eq!(header_footer_undrawable(hf.clone()), None);
    engine.add_header_footer(id, pages.clone(), hf.clone(), false).unwrap();
    assert!(engine.page_marks(id).unwrap().contains(&PageMarkKind::HeaderFooter));
    assert!(engine.render_without_marks(id, PageMarkKind::HeaderFooter, 0, 0.25).unwrap().is_some());
    engine.add_header_footer(id, pages.clone(), hf, true).unwrap();

    let mut wm = default_watermark();
    assert_eq!(wm.rotation, 45.0);
    wm.text = "DRAFT".into();
    engine.add_watermark(id, vec![0], wm.clone(), false, None).unwrap();
    wm.text = "ΑΠΟΡΡΗΤΟ".into();
    assert_eq!(watermark_undrawable(wm).as_deref(), Some("Α"));

    let bg = default_background();
    assert!(bg.replace_backdrop);
    assert_eq!(engine.page_backdrops(id, vec![0, 1]).unwrap().len(), 2);
    engine.add_background(id, vec![0], bg, false, None).unwrap();
    let marks = engine.page_marks(id).unwrap();
    assert!(marks.contains(&PageMarkKind::Watermark) && marks.contains(&PageMarkKind::Background));
    for kind in [PageMarkKind::HeaderFooter, PageMarkKind::Watermark, PageMarkKind::Background] {
        engine.remove_marks(id, kind).unwrap();
    }
    assert!(engine.page_marks(id).unwrap().is_empty());
    assert!(engine.render_without_marks(id, PageMarkKind::Watermark, 0, 0.25).unwrap().is_none());

    let image = temp_file("mark.png", &png());
    engine.add_watermark(id, vec![0], default_watermark(), false, Some(MarkFileSource { path: image, page: 0 })).unwrap();
}

#[test]
fn attachments_and_scripts() {
    let (engine, id) = open();
    let path = temp_file("notes.txt", b"hello");
    let before = engine.summary(id).unwrap();
    let s = engine.attach_document_file(id, path).unwrap();
    assert!(s.dirty && !before.dirty);
    let t = toggle_text_script("x2".into(), 1, 2, true).unwrap();
    assert_eq!(t.text, "x²");
    assert!(text_script_is_in(t.text.clone(), t.start, t.end, true));
    assert_eq!(selected_paragraphs("one\ntwo\nthree".into(), 2, 6), vec![0, 1]);
    let aligns = set_paragraph_alignment("one\ntwo".into(), vec![], 4, 6, EditTextAlign::Center, Some(EditTextAlign::Left));
    assert_eq!(aligns.get(1).copied().flatten(), Some(EditTextAlign::Center));
}

#[test]
fn added_content_copies_pastes_and_previews_alone() {
    let (engine, id) = open();
    let rect = EditRect { x0: 100.0, y0: 100.0, x1: 300.0, y1: 114.4 };
    engine.add_text(id, 0, rect, "Copied".into(), default_added_text_style()).unwrap();
    let path = temp_file("copy.png", &png());
    engine.add_image(id, 0, path, Some(EditRect { x0: 100.0, y0: 200.0, x1: 160.0, y1: 260.0 })).unwrap();
    let items = engine.added_items(id, 0).unwrap();
    assert_eq!(items.len(), 2);

    // Text: pasted onto the same page, a step down and to the right of the original.
    engine.copy_added(id, 0, 0).unwrap();
    assert!(has_copied_content());
    engine.paste_added(id, 0).unwrap();
    let after = engine.added_items(id, 0).unwrap();
    assert_eq!(after.len(), 3);
    let pasted = &after[2];
    assert_eq!(pasted.text.as_deref(), Some("Copied"));
    assert!(pasted.rect.x0 > items[0].rect.x0 && pasted.rect.y0 > items[0].rect.y0, "stepped: {:?} from {:?}", pasted.rect, items[0].rect);

    // An image, into another page.
    engine.copy_added(id, 0, 1).unwrap();
    engine.paste_added(id, 1).unwrap();
    let other = engine.added_items(id, 1).unwrap();
    assert_eq!(other.len(), 1);
    assert!(other[0].image.is_some());

    // The item alone renders on a transparent page the size of the page beneath it.
    let alone = engine.added_content_alone(id, 0, 1, 1.0).unwrap();
    assert!(alone.width > 0 && alone.height > 0 && alone.error.is_none());
    let bg = engine.added_content_background(id, 0, 1, 1.0).unwrap();
    assert_eq!((alone.width, alone.height), (bg.width, bg.height));

    forget_copied_content();
    assert!(!has_copied_content());
    assert!(engine.paste_added(id, 0).is_err());
}

#[test]
fn redact_image_uses_the_given_look() {
    let (engine, id) = open();
    let pages = engine.summary(id).unwrap().pages.len() as u32;
    let Some(page) = (0..pages).find(|p| !engine.page_image_list(id, *p).unwrap().is_empty()) else { return };
    let before = engine.summary(id).unwrap().annotation_count;
    let look = crate::areas::convert_protect::RedactLook {
        fill: Some(vec![0.0, 0.0, 1.0]),
        overlay: "REDACTED".into(),
        font: "courier".into(),
        size: 0.0,
        color: vec![1.0, 1.0, 1.0],
        align: 1,
        repeat: false,
        outline: vec![0.0, 0.5, 0.0],
        opacity: 0.5,
        author: "Tester".into(),
    };
    let s = engine.redact_page_image_with(id, page, 0, look).unwrap();
    assert_eq!(s.annotation_count, before + 1);
}
