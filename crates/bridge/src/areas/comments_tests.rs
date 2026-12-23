//! The Comments area's engine calls, end to end on the showcase fixture (unit tests: the area's
//! records are not re-exported from the crate root, so `tests/comments.rs` can't name them).

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use super::*;


fn fixture() -> String {
    format!("{}/../../Fixtures/showcase.pdf", env!("CARGO_MANIFEST_DIR"))
}

fn open() -> (std::sync::Arc<Engine>, u64) {
    let engine = Engine::new();
    let doc = engine.open_file(fixture(), None).unwrap();
    (engine, doc.id)
}

fn pt(x: f64, y: f64) -> ViewPoint {
    ViewPoint { x, y }
}

fn comments_on(list: &CommentListing, page: u32) -> Vec<&CommentItem> {
    list.items.iter().filter(|c| c.page == page && c.is_comment).collect()
}

fn newest(list: &CommentListing, page: u32) -> CommentKey {
    let c = comments_on(list, page).into_iter().max_by_key(|c| c.index).unwrap();
    CommentKey { page: c.page, index: c.index }
}

#[test]
fn lists_the_showcase_comments_in_view_space() {
    let (engine, id) = open();
    let list = engine.comments(id).unwrap();
    assert!(list.allowed);
    assert!(!list.hidden);
    assert!(list.count > 0);
    let summary = engine.summary(id).unwrap();
    for c in list.items.iter().filter(|c| c.is_comment) {
        let page = &summary.pages[c.page as usize];
        assert!(c.frame.width >= 0.0 && c.frame.height >= 0.0);
        // Frames are on (or touch) the displayed page.
        assert!(c.frame.x <= f64::from(page.width) + 1.0 && c.frame.y <= f64::from(page.height) + 1.0, "{c:?}");
        assert!(!c.kind_label.is_empty());
        assert!(!c.parts.is_empty());
    }
}

#[test]
fn defaults_follow_pdfcraft() {
    let note = comment_tool_default_style(CommentTool::Note);
    assert!((note.color.red - 1.0).abs() < 1e-9 && (note.color.green - 0.82).abs() < 1e-9);
    let fh = comment_tool_default_style(CommentTool::FreehandHighlight);
    assert!((fh.opacity - 0.35).abs() < 1e-9 && (fh.width - 14.0).abs() < 1e-9);
    assert_eq!(comment_tool_default_style(CommentTool::TextBox).width, 0.0);
    assert_eq!(comment_tool_default_style(CommentTool::Rectangle).width, 2.0);
    assert!(!comment_default_author().is_empty());
}

#[test]
fn adds_a_sticky_note_and_edits_its_thread() {
    let (engine, id) = open();
    let before = engine.comments(id).unwrap().count;
    let style = comment_tool_default_style(CommentTool::Note);
    let s = engine.add_text_comment(id, 0, CommentTool::Note, pt(100.0, 100.0), None, "Hello".into(), style, "Tester".into()).unwrap();
    assert!(s.dirty);
    let list = engine.comments(id).unwrap();
    assert_eq!(list.count, before + 1);
    let key = newest(&list, 0);
    let note = list.items.iter().find(|c| c.page == key.page && c.index == key.index).unwrap();
    assert_eq!(note.subtype, "Text");
    assert_eq!(note.contents.as_deref(), Some("Hello"));
    assert_eq!(note.author.as_deref(), Some("Tester"));
    // The icon hangs from where it was placed.
    assert!((note.frame.x - 100.0).abs() < 1.5 && (note.frame.y - 100.0).abs() < 1.5, "{:?}", note.frame);

    engine.set_comment_contents(id, key, "Changed".into()).unwrap();
    engine.reply_to_comment(id, key, "A reply".into(), "Tester".into()).unwrap();
    engine.set_comment_status(id, key, CommentStatus::Accepted, "Tester".into()).unwrap();
    engine.mark_comment(id, key, true, "Tester".into()).unwrap();
    let list = engine.comments(id).unwrap();
    let note = list.items.iter().find(|c| c.page == key.page && c.index == key.index).unwrap();
    assert_eq!(note.contents.as_deref(), Some("Changed"));
    let thread: Vec<_> = list.items.iter().filter(|c| c.thread_top == Some(key) || c.parent == Some(key)).collect();
    assert!(thread.iter().any(|r| r.contents.as_deref() == Some("A reply") && r.state.is_none()));
    assert!(thread.iter().any(|r| r.state.as_deref() == Some("Accepted")));
    assert!(thread.iter().any(|r| r.is_mark && r.state.as_deref() == Some("Marked")));
    assert_eq!(list.count, before + 1, "replies and states are not counted as comments");
    assert!(list.reply_count >= 1);

    engine.delete_comments(id, vec![key]).unwrap();
    assert_eq!(engine.comments(id).unwrap().count, before);
}

#[test]
fn draws_moves_resizes_and_reshapes() {
    let (engine, id) = open();
    let rect = engine
        .add_drawn_comment(id, 1, CommentTool::Rectangle, vec![pt(50.0, 60.0), pt(150.0, 120.0)], comment_tool_default_style(CommentTool::Rectangle), "T".into())
        .unwrap();
    assert!(rect.is_some());
    let list = engine.comments(id).unwrap();
    let key = newest(&list, 1);
    let item = list.items.iter().find(|c| c.page == 1 && c.index == key.index).unwrap();
    assert_eq!(item.subtype, "Square");
    assert!(item.resizable);
    assert!((item.frame.x - 50.0).abs() < 3.0 && (item.frame.y - 60.0).abs() < 3.0, "{:?}", item.frame);

    engine.move_comments(id, vec![key], 10.0, 20.0).unwrap();
    let moved = engine.comments(id).unwrap().items.into_iter().find(|c| c.page == 1 && c.index == key.index).unwrap();
    assert!((moved.frame.x - item.frame.x - 10.0).abs() < 0.5 && (moved.frame.y - item.frame.y - 20.0).abs() < 0.5, "{:?}", moved.frame);

    engine.resize_comment(id, key, ViewRect { x: 60.0, y: 80.0, width: 200.0, height: 100.0 }).unwrap();
    let sized = engine.comments(id).unwrap().items.into_iter().find(|c| c.page == 1 && c.index == key.index).unwrap();
    assert!((sized.frame.width - 200.0).abs() < 3.0 && (sized.frame.height - 100.0).abs() < 3.0, "{:?}", sized.frame);

    // Too small to mean anything: nothing is added.
    let none = engine.add_drawn_comment(id, 1, CommentTool::Oval, vec![pt(10.0, 10.0), pt(10.5, 10.5)], comment_tool_default_style(CommentTool::Oval), "T".into());
    assert!(none.unwrap().is_none());

    engine
        .add_drawn_comment(id, 1, CommentTool::Line, vec![pt(40.0, 300.0), pt(240.0, 300.0)], comment_tool_default_style(CommentTool::Line), "T".into())
        .unwrap();
    let list = engine.comments(id).unwrap();
    let line_key = newest(&list, 1);
    let line = list.items.iter().find(|c| c.page == 1 && c.index == line_key.index).unwrap();
    assert!(line.reshapable);
    assert_eq!(line.points.len(), 2);
    engine.reshape_comment(id, line_key, vec![pt(40.0, 300.0), pt(240.0, 400.0)]).unwrap();
    let line = engine.comments(id).unwrap().items.into_iter().find(|c| c.page == 1 && c.index == line_key.index).unwrap();
    assert!((line.points[1].y - 400.0).abs() < 1.0, "{:?}", line.points);

    let ink = engine.add_drawn_comment(
        id,
        1,
        CommentTool::Ink,
        vec![pt(300.0, 300.0), pt(320.0, 310.0), pt(340.0, 330.0)],
        comment_tool_default_style(CommentTool::Ink),
        "T".into(),
    );
    assert!(ink.unwrap().is_some());
    let erased = engine.erase_drawings(id, 1, vec![pt(290.0, 290.0), pt(350.0, 340.0)], 30.0).unwrap();
    assert!(erased.is_some());
}

#[test]
fn text_boxes_callouts_and_carets() {
    let (engine, id) = open();
    let before = engine.comments(id).unwrap().count;
    let style = comment_tool_default_style(CommentTool::TextBox);
    engine.add_text_comment(id, 2, CommentTool::TextBox, pt(80.0, 80.0), None, "Box".into(), style.clone(), "T".into()).unwrap();
    engine.add_text_comment(id, 2, CommentTool::TextBox, pt(80.0, 200.0), Some(pt(280.0, 260.0)), "Dragged box".into(), style, "T".into()).unwrap();
    let list = engine.comments(id).unwrap();
    let dragged = list.items.iter().find(|c| c.contents.as_deref() == Some("Dragged box")).unwrap();
    assert!((dragged.frame.width - 200.0).abs() < 2.0, "{:?}", dragged.frame);
    engine
        .add_text_comment(id, 2, CommentTool::Callout, pt(300.0, 400.0), Some(pt(380.0, 330.0)), "Look".into(), comment_tool_default_style(CommentTool::Callout), "T".into())
        .unwrap();
    engine.add_text_comment(id, 2, CommentTool::Caret, pt(200.0, 500.0), None, "insert".into(), comment_tool_default_style(CommentTool::Caret), "T".into()).unwrap();
    let list = engine.comments(id).unwrap();
    assert_eq!(list.count, before + 4);
    assert!(list.items.iter().any(|c| c.kind_label == "Callout"));
    assert!(list.items.iter().any(|c| c.subtype == "Caret"));
}

#[test]
fn marks_text_and_replaces_it() {
    let (engine, id) = open();
    let summary = engine.summary(id).unwrap();
    let (w, h) = (f64::from(summary.pages[0].width), f64::from(summary.pages[0].height));
    // A drag across the whole first page selects all of its text.
    let rects = engine.comment_text_selection(id, 0, pt(0.0, 0.0), pt(w, h)).unwrap();
    assert!(!rects.is_empty(), "the showcase's first page has text");
    let added = engine
        .add_text_markup(id, 0, CommentTool::Highlight, pt(0.0, 0.0), pt(w / 2.0, h / 4.0), comment_tool_default_style(CommentTool::Highlight), "T".into())
        .unwrap();
    assert!(added.is_some());
    let list = engine.comments(id).unwrap();
    let hl = list.items.iter().filter(|c| c.subtype == "Highlight" && c.page == 0).max_by_key(|c| c.index).unwrap();
    assert!(hl.is_markup && !hl.parts.is_empty());

    let replaced = engine
        .replace_text(
            id,
            0,
            pt(0.0, 0.0),
            pt(w / 3.0, h / 5.0),
            "new words".into(),
            comment_tool_default_style(CommentTool::ReplaceText),
            comment_tool_default_style(CommentTool::Caret),
            "T".into(),
        )
        .unwrap();
    assert!(replaced.is_some());
    assert!(engine.comments(id).unwrap().items.iter().any(|c| c.kind_label == "Replace text"));
}

#[test]
fn marks_an_existing_selection_from_its_quads() {
    let (engine, id) = open();
    let before = engine.comments(id).unwrap().count;
    let style = comment_tool_default_style(CommentTool::Squiggly);
    // Two lines' quads (PDF user space, eight numbers each), as Navigation's selection holds them.
    let quads = vec![72.0, 720.0, 300.0, 720.0, 72.0, 706.0, 300.0, 706.0, 72.0, 700.0, 200.0, 700.0, 72.0, 686.0, 200.0, 686.0];
    let added = engine.add_quads_markup(id, 0, CommentTool::Squiggly, quads, style.clone(), "Quad".into()).unwrap();
    assert!(added.is_some_and(|s| s.dirty));
    let list = engine.comments(id).unwrap();
    assert_eq!(list.count, before + 1);
    let sq = list.items.iter().filter(|c| c.subtype == "Squiggly" && c.page == 0).max_by_key(|c| c.index).unwrap();
    assert!(sq.is_markup);
    assert_eq!(sq.author.as_deref(), Some("Quad"));
    assert_eq!(sq.parts.len(), 2, "one part per quad: {:?}", sq.parts);

    // Nothing to mark: no quads, a partial quad, or numbers that aren't.
    assert!(engine.add_quads_markup(id, 0, CommentTool::Highlight, vec![], style.clone(), "Q".into()).unwrap().is_none());
    assert!(engine.add_quads_markup(id, 0, CommentTool::Highlight, vec![1.0, 2.0, 3.0], style.clone(), "Q".into()).unwrap().is_none());
    assert!(engine.add_quads_markup(id, 0, CommentTool::Highlight, vec![f64::NAN; 8], style.clone(), "Q".into()).unwrap().is_none());
    // Only the markup tools mark text.
    assert!(engine.add_quads_markup(id, 0, CommentTool::Ink, vec![0.0; 8], style.clone(), "Q".into()).is_err());
    assert!(engine.add_quads_markup(id, 999, CommentTool::Highlight, vec![0.0; 8], style, "Q".into()).is_err());
    assert_eq!(engine.comments(id).unwrap().count, before + 1);
}

#[test]
fn copies_pastes_hides_and_flattens() {
    let (engine, id) = open();
    engine.add_text_comment(id, 0, CommentTool::Note, pt(60.0, 60.0), None, "Copy me".into(), comment_tool_default_style(CommentTool::Note), "T".into()).unwrap();
    let list = engine.comments(id).unwrap();
    let key = newest(&list, 0);
    let xfdf = engine.copy_comments(id, vec![key]).unwrap();
    assert_eq!(copied_comment_count(xfdf.clone()), 1);
    assert!(engine.copied_comment_bounds(id, 3, xfdf.clone()).unwrap().is_some());
    let before = list.count;
    engine.paste_comments(id, xfdf, 3, pt(200.0, 200.0)).unwrap();
    let list = engine.comments(id).unwrap();
    assert_eq!(list.count, before + 1);
    let pasted = list.items.iter().find(|c| c.page == 3 && c.contents.as_deref() == Some("Copy me")).unwrap();
    let centre = (pasted.frame.x + pasted.frame.width / 2.0, pasted.frame.y + pasted.frame.height / 2.0);
    assert!((centre.0 - 200.0).abs() < 2.0 && (centre.1 - 200.0).abs() < 2.0, "{centre:?}");

    engine.set_comments_hidden(id, true).unwrap();
    assert!(engine.comments(id).unwrap().hidden);
    engine.set_comments_hidden(id, false).unwrap();
    assert!(!engine.comments(id).unwrap().hidden);

    let data = engine.export_comment_data(id, "xfdf".into()).unwrap();
    assert!(String::from_utf8_lossy(&data).contains("xfdf"));
    let pdf = engine.summarize_comments(id, "Author".into()).unwrap();
    assert!(pdf.starts_with(b"%PDF"));
    assert_eq!(engine.comment_summary_sorts(), vec!["Page", "Author", "Date", "Type"]);

    // Importing the exported data adds the comments again.
    let count = engine.comments(id).unwrap().count;
    engine.import_comments(id, "back.xfdf".into(), data).unwrap();
    assert!(engine.comments(id).unwrap().count >= count);

    let before = engine.comments(id).unwrap().count;
    let flat = engine.flatten_comments(id).unwrap();
    assert!(flat.dirty);
    // Flatten takes what it can draw into the pages (comments re-imported from XFDF may keep one
    // it can't).
    assert!(engine.comments(id).unwrap().count < before);
}

#[test]
fn colours_attaches_and_reads_defaults() {
    let (engine, id) = open();
    engine
        .add_drawn_comment(id, 4, CommentTool::Arrow, vec![pt(50.0, 50.0), pt(200.0, 90.0)], comment_tool_default_style(CommentTool::Arrow), "T".into())
        .unwrap();
    let key = newest(&engine.comments(id).unwrap(), 4);
    let d = engine.comment_default_from(id, key).unwrap().unwrap();
    assert_eq!(d.tool, CommentTool::Arrow);
    let blue = CommentColor { red: 0.0, green: 0.47, blue: 0.84 };
    engine.color_comments(id, vec![key], blue).unwrap();
    let c = engine.comments(id).unwrap().items.into_iter().find(|c| c.page == 4 && c.index == key.index).unwrap();
    assert_eq!(c.color_key, "0077D6");

    engine
        .add_attachment_comment(id, 4, pt(300.0, 300.0), "notes.txt".into(), b"hello".to_vec(), comment_tool_default_style(CommentTool::Attach), "T".into())
        .unwrap();
    let list = engine.comments(id).unwrap();
    let att = list.items.iter().find(|c| c.subtype == "FileAttachment" && c.page == 4).unwrap();
    assert_eq!(att.attachment.as_ref().map(|a| a.name.as_str()), Some("notes.txt"));
    let file = engine.comment_attachment_file(id, CommentKey { page: att.page, index: att.index }).unwrap();
    assert_eq!(file.data, b"hello");
}
