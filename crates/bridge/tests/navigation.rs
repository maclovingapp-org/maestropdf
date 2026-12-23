//! The reading panels' and canvas's calls: text, search, links, bookmarks, layers, attachments,
//! thumbnails, snapshot and word count.

use maestro_core::Engine;

fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn open() -> (std::sync::Arc<Engine>, u64) {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    (engine, doc.id)
}

/// The first page with text, and a word on it.
fn page_with_text(engine: &Engine, id: u64) -> (u32, String) {
    let pages = engine.summary(id).unwrap().pages.len() as u32;
    for p in 0..pages {
        let layout = engine.page_text_layout(id, p).unwrap();
        if layout.glyph_count > 5 {
            let run = engine.text_run(id, p, 0, layout.glyph_count - 1).unwrap();
            if let Some(word) = run.text.split_whitespace().find(|w| w.chars().count() >= 4 && w.chars().all(char::is_alphabetic)) {
                return (p, word.to_owned());
            }
        }
    }
    panic!("the showcase has no text");
}

#[test]
fn text_layout_selection_and_copy() {
    let (engine, id) = open();
    let (page, _) = page_with_text(&engine, id);
    let layout = engine.page_text_layout(id, page).unwrap();
    assert!(!layout.lines.is_empty());
    let line = layout.lines[0];
    let (cx, cy) = ((line.x0 + line.x1) / 2.0, (line.y0 + line.y1) / 2.0);
    let glyph = engine.text_glyph_at(id, page, cx, cy, true).unwrap().expect("a glyph near the first line");
    let word = engine.text_click_unit(id, page, glyph, 2).unwrap().expect("a word");
    assert!(word.start <= glyph && glyph <= word.end);
    let whole = engine.text_click_unit(id, page, glyph, 4).unwrap().unwrap();
    assert_eq!(whole.start, 0);
    assert_eq!(whole.end, layout.glyph_count - 1);
    let run = engine.text_run(id, page, word.end, word.start).unwrap();
    assert!(!run.text.is_empty());
    assert!(!run.rects.is_empty());
    assert_eq!(run.quads.len(), run.rects.len() * 8);
    // Out-of-range glyphs clamp instead of failing.
    assert!(engine.text_run(id, page, 0, u32::MAX).is_ok());
    let mut everything = line;
    (everything.x0, everything.y0, everything.x1, everything.y1) = (0.0, 0.0, 2000.0, 2000.0);
    let column = engine.text_column(id, page, everything).unwrap();
    assert!(!column.text.is_empty());
    assert!(engine.document_text(id).unwrap().contains(run.text.split_whitespace().next().unwrap()));
    assert!(engine.page_text_layout(id, 9999).is_err());
}

#[test]
fn search_finds_words_with_options() {
    let (engine, id) = open();
    let (page, word) = page_with_text(&engine, id);
    let hits = engine.find_on_page(id, page, word.to_lowercase(), false, false).unwrap();
    assert!(!hits.is_empty(), "{word}");
    assert!(hits.iter().all(|h| h.end > h.start && !h.rects.is_empty() && h.page == page));
    assert!(hits[0].hit.to_lowercase().contains(&word.to_lowercase()));
    let exact = engine.find_on_page(id, page, word.to_uppercase(), true, false).unwrap();
    assert!(exact.len() <= hits.len());
    assert!(engine.find_on_page(id, page, "   ".into(), false, false).unwrap().is_empty());
    assert!(engine.find_on_page(id, page, "zqxjzqxj".into(), false, true).unwrap().is_empty());
}

#[test]
fn markup_from_a_selection_is_one_undo_step() {
    let (engine, id) = open();
    let (page, _) = page_with_text(&engine, id);
    let before = engine.summary(id).unwrap().annotation_count;
    let run = engine.text_run(id, page, 0, 3).unwrap();
    let after = engine.selection_add_text_markup(id, page, "highlight".into(), run.quads, None, "Tester".into()).unwrap();
    assert_eq!(after.annotation_count, before + 1);
    assert!(after.dirty);
    assert!(engine.selection_add_text_markup(id, page, "underline".into(), vec![], None, "Tester".into()).is_err());
    assert_eq!(engine.undo(id).unwrap().annotation_count, before);
}

#[test]
fn links_are_listed_in_view_space() {
    let (engine, id) = open();
    let pages = engine.summary(id).unwrap().pages;
    for (p, size) in pages.iter().enumerate() {
        for link in engine.page_links(id, p as u32).unwrap() {
            assert!(link.rect.x1 >= link.rect.x0 && link.rect.y1 >= link.rect.y0);
            assert!(link.rect.x0 > -1.0 && link.rect.x1 < size.width + 1.0, "{:?}", link.rect);
            let _ = format!("{:?}", link.destination);
        }
    }
    assert!(engine.page_links(id, 9999).unwrap().is_empty());
}

#[test]
fn document_urls_are_checked() {
    let engine = Engine::new();
    let check_document_url = |s: String| engine.check_document_url(s);
    let ok = check_document_url("https://example.com/a".into());
    assert_eq!(ok.url.as_deref(), Some("https://example.com/a"));
    assert_eq!(ok.host.as_deref(), Some("example.com"));
    assert!(!ok.is_email);
    assert!(check_document_url("mailto:someone@example.com".into()).is_email);
    let refused = check_document_url("file:///etc/passwd".into());
    assert!(refused.url.is_none() && refused.refusal.is_some());
}

#[test]
fn bookmarks_add_rename_style_move_copy_paste_delete() {
    let (engine, id) = open();
    let start = engine.outline(id).unwrap().rows.iter().filter(|r| r.path.len() == 1).count() as u32;
    assert!(engine.reading_permissions(id).unwrap().assemble);
    engine.bookmark_add(id, 1, None, Some(100.0)).unwrap();
    let rows = engine.outline(id).unwrap().rows;
    let new = rows.iter().find(|r| r.path == vec![start]).expect("the new bookmark");
    assert_eq!(new.title, "Untitled");
    assert_eq!(new.page, Some(1));
    engine.bookmark_rename(id, vec![start], "Chapter".into()).unwrap();
    engine.bookmark_set_style(id, vec![start], Some(true), None).unwrap();
    engine.bookmark_set_color(id, vec![start], 1.0, 0.0, 0.0).unwrap();
    engine.bookmark_set_page(id, vec![start], 2).unwrap();
    let row = engine.outline(id).unwrap().rows.into_iter().find(|r| r.path == vec![start]).unwrap();
    assert_eq!(row.title, "Chapter");
    assert!(row.bold && !row.italic);
    assert_eq!(row.page, Some(2));
    assert!(row.color.is_some());
    // Copy, paste after it, then indent the copy under the original.
    assert!(!engine.bookmark_copy(id, vec![start]).unwrap().truncated);
    assert!(engine.bookmark_can_paste());
    let pasted = engine.bookmark_paste(id, vec![], start + 1).unwrap();
    assert_eq!(pasted.unmapped, 0);
    engine.bookmark_move(id, vec![start + 1], vec![start], u32::MAX).unwrap();
    let rows = engine.outline(id).unwrap().rows;
    let parent = rows.iter().find(|r| r.path == vec![start]).unwrap();
    assert_eq!(parent.child_count, 1);
    assert!(rows.iter().any(|r| r.path == vec![start, 0] && r.title == "Chapter"));
    engine.bookmark_delete(id, vec![start]).unwrap();
    assert_eq!(engine.outline(id).unwrap().rows.iter().filter(|r| r.path.len() == 1).count() as u32, start);
    assert!(engine.bookmark_rename(id, vec![999], "x".into()).is_err());
}

#[test]
fn text_styles_and_structure_bookmarks() {
    let (engine, id) = open();
    let styles = engine.text_styles(id).unwrap();
    assert!(!styles.is_empty());
    assert!(engine.bookmarks_from_text_styles(id, vec![]).is_err());
    let before = engine.outline(id).unwrap().rows.len();
    engine.bookmarks_from_text_styles(id, vec![0]).unwrap();
    assert!(engine.outline(id).unwrap().rows.len() > before);
    // A document without tagged headings may refuse; either way it never panics.
    let _ = engine.bookmarks_from_structure(id);
}

#[test]
fn layers_toggle_and_reset() {
    let (engine, id) = open();
    let layers = engine.layers(id).unwrap();
    assert_eq!(layers.len() as u32, engine.summary(id).unwrap().layer_count);
    if let Some(first) = layers.first() {
        engine.set_layer_visible(id, 0, !first.visible).unwrap();
        assert_eq!(engine.layers(id).unwrap()[0].visible, !first.visible);
        engine.reset_layers(id).unwrap();
        assert_eq!(engine.layers(id).unwrap()[0].visible, first.visible);
    }
    // Out of range is ignored.
    engine.set_layer_visible(id, 999, true).unwrap();
}

#[test]
fn attach_read_and_delete_a_file() {
    let (engine, id) = open();
    let dir = std::env::temp_dir().join(format!("maestro-nav-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("notes.txt");
    std::fs::write(&path, b"hello attachments").unwrap();
    let before = engine.attachments(id).unwrap().len();
    engine.attach_file(id, path.to_string_lossy().into_owned()).unwrap();
    let list = engine.attachments(id).unwrap();
    assert_eq!(list.len(), before + 1);
    let (index, row) = list.iter().enumerate().find(|(_, a)| a.name.starts_with("notes")).unwrap();
    assert!(!row.is_pdf);
    assert!(row.page_label.is_none());
    assert_eq!(engine.attachment_bytes(id, index as u32).unwrap(), b"hello attachments");
    engine.delete_attachment(id, row.delete_key.clone().unwrap()).unwrap();
    assert_eq!(engine.attachments(id).unwrap().len(), before);
    assert!(engine.attachment_bytes(id, 999).is_err());
    assert!(engine.attach_file(id, "/nonexistent/file".into()).is_err());
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn thumbnails_snapshot_and_page_moves() {
    let (engine, id) = open();
    let thumbs = engine.render_thumbnails(id, vec![0, 1, 9999], 120).unwrap();
    assert_eq!(thumbs.len(), 2);
    for t in &thumbs {
        assert!(t.error.is_none(), "{:?}", t.error);
        assert_eq!(t.rgba.len(), (t.width * t.height * 4) as usize);
        assert!((t.width as i64 - 120).abs() <= 2, "{}", t.width);
    }
    let mut area = engine.page_text_layout(id, 0).unwrap().lines.into_iter().next().unwrap();
    (area.x0, area.y0, area.x1, area.y1) = (10.0, 10.0, 110.0, 60.0);
    let shot = engine.render_region(id, 0, area, 2.0).unwrap();
    assert_eq!((shot.width, shot.height), (200, 100));
    let n = engine.summary(id).unwrap().pages.len();
    let all: Vec<u32> = (0..n as u32).collect();
    assert!(engine.thumbnail_delete_pages(id, all).is_err(), "never every page");
    let label = engine.summary(id).unwrap().pages[0].label.clone();
    let moved = engine.thumbnail_move_pages(id, vec![0], 2).unwrap();
    assert_eq!(moved.pages.len(), n);
    assert!(moved.dirty);
    let deleted = engine.thumbnail_delete_pages(id, vec![0]).unwrap();
    assert_eq!(deleted.pages.len(), n - 1);
    let _ = label;
}

#[test]
fn a_file_dropped_between_thumbnails_is_inserted_there() {
    let (engine, id) = open();
    let n = engine.summary(id).unwrap().pages.len();
    let after = engine.thumbnail_insert_file(id, fixture(), 1).unwrap();
    assert_eq!(after.pages.len(), n * 2);
    let end = engine.thumbnail_insert_file(id, fixture(), u32::MAX).unwrap();
    assert_eq!(end.pages.len(), n * 3);
    assert!(engine.thumbnail_insert_file(id, "/nonexistent.pdf".into(), 0).is_err());
    let _ = engine.page_annotation_rects(id, 0).unwrap();
}

#[test]
fn word_count_counts_the_document_and_a_page() {
    let (engine, id) = open();
    let (page, _) = page_with_text(&engine, id);
    let all = engine.navigation_word_count(id, None, false, false, false).unwrap();
    let one = engine.navigation_word_count(id, Some(page), false, false, false).unwrap();
    assert!(all.total.words >= one.total.words && one.total.words > 0);
    assert!(all.total.characters >= all.total.characters_without_spaces);
    assert_eq!(one.pages_counted, 1);
    assert!(engine.navigation_word_count(id, Some(9999), false, false, false).is_err());
}

#[test]
fn rich_copy_gives_html_for_a_run() {
    let (engine, id) = open();
    let (page, _) = page_with_text(&engine, id);
    let layout = engine.page_text_layout(id, page).unwrap();
    let html = engine.text_rich_copy(id, page, 0, layout.glyph_count.min(40) - 1).unwrap();
    let html = html.expect("styled text for a run");
    assert!(html.contains('<'), "an HTML fragment: {html}");
    // Clamped like a plain run.
    assert!(engine.text_rich_copy(id, page, u32::MAX, 0).is_ok());
}

#[test]
fn a_picture_under_a_point_copies_as_pixels_and_as_a_file() {
    let (engine, id) = open();
    let summary = engine.summary(id).unwrap();
    let mut found = None;
    'pages: for (p, info) in summary.pages.iter().enumerate() {
        for i in 1..20 {
            for j in 1..20 {
                let (x, y) = (info.width * i as f32 / 20.0, info.height * j as f32 / 20.0);
                if let Some(index) = engine.navigation_image_at(id, p as u32, x, y).unwrap() {
                    found = Some((p as u32, index));
                    break 'pages;
                }
            }
        }
    }
    let Some((page, index)) = found else {
        eprintln!("the showcase has no picture; skipping");
        return;
    };
    let pixels = engine.navigation_copy_image(id, page, index).unwrap();
    assert!(pixels.width > 0 && pixels.height > 0);
    assert_eq!(pixels.rgba.len(), (pixels.width * pixels.height * 4) as usize);
    let file = engine.navigation_copy_image_file(id, page, index).unwrap();
    assert!(!file.bytes.is_empty());
    assert!(file.name.ends_with(&format!(".{}", file.extension)), "{}", file.name);
    assert!(file.name.contains(&format!("p{} img{}", page + 1, index + 1)), "{}", file.name);
}

#[test]
fn remote_links_resolve_against_the_document_folder() {
    let (engine, id) = open();
    let relative = engine.resolve_remote_link(id, "other.pdf".into()).unwrap();
    assert!(!relative.absolute);
    let path = relative.path.expect("a relative file resolves next to the document");
    assert!(path.starts_with('/') && path.ends_with("other.pdf"), "{path}");
    let absolute = engine.resolve_remote_link(id, "/tmp/other.pdf".into()).unwrap();
    assert!(absolute.absolute);
    assert_eq!(absolute.path.as_deref(), Some("/tmp/other.pdf"));
    let url = engine.resolve_remote_link(id, "https://example.com/a.pdf".into()).unwrap();
    assert!(url.path.is_none() && url.refusal.is_some());
    // The page's top edge in user space is the top of the page as displayed.
    let page = &engine.summary(id).unwrap().pages[0];
    let top = engine.destination_view_top(id, 0, page.height).unwrap();
    assert!(top.is_some());
}
