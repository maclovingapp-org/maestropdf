import Foundation

/// What hovering a comment on the page says (upstream `comments::hover_tip`, `describe` and
/// `tips_shown`), and which comment is under a point.
enum CommentHoverTip {
    /// Who wrote `a` and what it says, as Acrobat's popups do. Replies and Fill & Sign's marks
    /// say nothing; neither does a highlight with no text of its own when Settings says so.
    static func text(_ a: CommentItem, hideEmptyHighlight: Bool) -> String? {
        let body = a.contents ?? ""
        let emptyHighlight = a.subtype == "Highlight" && body.isEmpty
        if a.isReply || a.fillSign || (hideEmptyHighlight && emptyHighlight) { return nil }
        let who = a.author ?? a.subtype
        return body.isEmpty ? who : "\(who)\n\(body)"
    }

    /// Tips show with the Select tool and the comment tools, but not with the freehand ones (the
    /// tip would sit under the pen), during a gesture, or while the composer is open.
    static func shown(tool: CommentTool?, gesture: CommentGesture?, composing: Bool) -> Bool {
        if gesture != nil || composing { return false }
        if let tool, tool.isFreehand { return false }
        return true
    }

    /// The comments whose parts (view space, 3 pt of slack) hold `p`.
    static func under(_ items: [CommentItem], at p: ViewPoint) -> [CommentItem] {
        items.filter { a in
            a.parts.contains { r in p.x >= r.x - 3 && p.x <= r.x + r.width + 3 && p.y >= r.y - 3 && p.y <= r.y + r.height + 3 }
        }
    }

    /// The topmost comment under `p` (the renderer paints in `/Annots` order).
    static func topItem(_ items: [CommentItem], at p: ViewPoint) -> CommentItem? {
        under(items, at: p).max { $0.index < $1.index }
    }

    /// The tip of the topmost comment under `p` among those with something to say.
    static func top(_ items: [CommentItem], at p: ViewPoint, hideEmptyHighlight: Bool) -> String? {
        under(items, at: p)
            .compactMap { a in text(a, hideEmptyHighlight: hideEmptyHighlight).map { (a.index, $0) } }
            .max { $0.0 < $1.0 }?.1
    }
}
