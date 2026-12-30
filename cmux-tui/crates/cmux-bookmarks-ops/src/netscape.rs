//! The Netscape bookmark file (bookmarks.md section 3): the HTML every
//! browser imports and exports. [`read`] is tolerant (tags in any case,
//! missing `</DT>` and `<p>`, unknown attributes and stray text are fine;
//! entries without a URL scheme are skipped); [`write`] gives the Bookmarks
//! Bar as the folder marked `PERSONAL_TOOLBAR_FOLDER="true"`, then Other
//! Bookmarks' children at the top level, and [`read`] returns the same tree.

use cmux_bookmarks_core::{
    BOOKMARKS_BAR, BookmarkImportNode, MAX_BOOKMARK_DEPTH, OTHER_BOOKMARKS, Tree, validate_url,
};

/// A parsed file: the toolbar folder's children (`None` when the file has
/// none) and every other top-level node, in file order.
#[derive(Debug, Clone, Default)]
pub struct Document {
    pub bar: Option<Vec<BookmarkImportNode>>,
    pub other: Vec<BookmarkImportNode>,
    /// The file nests folders deeper than [`MAX_BOOKMARK_DEPTH`]: the
    /// reader kept nothing below that depth (it never builds or walks a
    /// deeper tree), and an import of it is refused as too deep.
    pub too_deep: bool,
}

/// Nodes in `nodes`, their descendants included.
pub fn count(nodes: &[BookmarkImportNode]) -> usize {
    nodes.iter().fold(0usize, |acc, node| {
        acc.saturating_add(1).saturating_add(node.children.as_deref().map_or(0, count))
    })
}

impl Document {
    /// Nodes in the file.
    pub fn count(&self) -> usize {
        self.bar.as_deref().map_or(0, count).saturating_add(count(&self.other))
    }

    /// The whole file as the children of one "Imported" folder: the toolbar
    /// folder stays a subfolder named `bar_title`.
    pub fn nodes(self, bar_title: &str) -> Vec<BookmarkImportNode> {
        let Some(bar) = self.bar else { return self.other };
        let mut nodes = vec![folder(bar_title, None, bar)];
        nodes.extend(self.other);
        nodes
    }
}

pub(crate) fn folder(
    title: &str,
    created_ms: Option<u64>,
    children: Vec<BookmarkImportNode>,
) -> BookmarkImportNode {
    BookmarkImportNode {
        kind: "folder".into(),
        title: title.into(),
        url: None,
        created_ms,
        children: Some(children),
    }
}

pub(crate) fn link(title: &str, url: &str, created_ms: Option<u64>) -> BookmarkImportNode {
    BookmarkImportNode {
        kind: "url".into(),
        title: title.into(),
        url: Some(url.into()),
        created_ms,
        children: None,
    }
}

struct OpenFolder {
    title: String,
    created_ms: Option<u64>,
    toolbar: bool,
    anonymous: bool,
}

/// Reads a Netscape bookmark file.
pub fn read(html: &str) -> Document {
    let mut scanner = Scanner::new(html);
    let mut stack: Vec<Vec<BookmarkImportNode>> = vec![Vec::new()];
    let mut open: Vec<OpenFolder> = Vec::new();
    let mut queued: Option<OpenFolder> = None;
    let mut bar = None;
    let mut saw_root_list = false;
    // Lists open below the depth limit: counted, never built.
    let mut beyond = 0usize;
    let mut too_deep = false;
    while let Some(tag) = scanner.next_tag(beyond > 0) {
        if beyond > 0 {
            match tag {
                Tag::Dl => beyond = beyond.saturating_add(1),
                Tag::CloseDl => beyond = beyond.saturating_sub(1),
                Tag::H3 { .. } | Tag::A { .. } | Tag::Other => {}
            }
            continue;
        }
        match tag {
            Tag::H3 { add_date, toolbar } => {
                let title = decode(scanner.text_until(b"</h3"));
                queued = Some(OpenFolder {
                    title,
                    created_ms: date_ms(add_date),
                    toolbar: toolbar.is_some_and(|value| value.eq_ignore_ascii_case("true")),
                    anonymous: false,
                });
            }
            Tag::A { href, add_date } => {
                let title = decode(scanner.text_until(b"</a"));
                let Some(raw_href) = href else { continue };
                let decoded_href;
                let href = if raw_href.as_bytes().contains(&b'&') {
                    decoded_href = decode(raw_href);
                    decoded_href.as_str()
                } else {
                    raw_href.trim()
                };
                // A link the store would refuse (no scheme, unparsable, too long) is
                // skipped, so one bad entry never refuses the whole file.
                if validate_url(href).is_err() {
                    continue;
                }
                let created = date_ms(add_date);
                if let Some(level) = stack.last_mut() {
                    level.push(BookmarkImportNode {
                        kind: "url".into(),
                        title,
                        url: Some(href.into()),
                        created_ms: created,
                        children: None,
                    });
                }
            }
            Tag::Dl => {
                if !saw_root_list && queued.is_none() {
                    // The file's outer list is the root itself.
                    saw_root_list = true;
                    continue;
                }
                saw_root_list = true;
                // `stack` holds the root's level and one per open list.
                if stack.len() > MAX_BOOKMARK_DEPTH {
                    queued = None;
                    beyond = 1;
                    too_deep = true;
                    continue;
                }
                // A list with no heading keeps its items in the parent.
                open.push(queued.take().unwrap_or(OpenFolder {
                    title: String::new(),
                    created_ms: None,
                    toolbar: false,
                    anonymous: true,
                }));
                stack.push(Vec::new());
            }
            Tag::CloseDl => {
                if stack.len() > 1
                    && let Some(folder) = open.pop()
                    && let Some(children) = stack.pop()
                {
                    close(folder, children, &mut stack, &mut bar);
                }
            }
            Tag::Other => {}
        }
    }
    // Unclosed lists at the end of a truncated file still count.
    while stack.len() > 1
        && let Some(folder) = open.pop()
        && let Some(children) = stack.pop()
    {
        close(folder, children, &mut stack, &mut bar);
    }
    if let Some(open) = queued
        && let Some(level) = stack.last_mut()
    {
        level.push(BookmarkImportNode {
            kind: "folder".into(),
            title: open.title,
            url: None,
            created_ms: open.created_ms,
            children: Some(Vec::new()),
        });
    }
    Document { bar, other: stack.into_iter().next().unwrap_or_default(), too_deep }
}

fn close(
    open: OpenFolder,
    children: Vec<BookmarkImportNode>,
    stack: &mut [Vec<BookmarkImportNode>],
    bar: &mut Option<Vec<BookmarkImportNode>>,
) {
    let top_level = stack.len() == 1;
    let Some(level) = stack.last_mut() else { return };
    if open.toolbar && bar.is_none() && top_level {
        *bar = Some(children);
    } else if open.anonymous {
        level.extend(children);
    } else {
        level.push(BookmarkImportNode {
            kind: "folder".into(),
            title: open.title,
            url: None,
            created_ms: open.created_ms,
            children: Some(children),
        });
    }
}

/// Exact truncation of a finite non-negative `f64` strictly below `9.0e15` (`< 2^53`) to `u64`
/// without a potentially-truncating float-to-integer cast.
#[inline]
fn positive_f64_to_u64_trunc(ms: f64) -> Option<u64> {
    if !ms.is_finite() || !(0.0..9.0e15).contains(&ms) {
        return None;
    }
    let bits = ms.to_bits();
    let exp = (bits >> 52) & 0x7ff;
    if exp < 1023 {
        return Some(0);
    }
    let shift = u32::try_from(exp.saturating_sub(1023)).ok()?;
    let mantissa = (bits & 0x000f_ffff_ffff_ffff) | (1u64 << 52);
    if shift <= 52 {
        Some(mantissa >> 52u32.saturating_sub(shift))
    } else {
        mantissa.checked_shl(shift.saturating_sub(52))
    }
}

/// `ADD_DATE` in seconds (some writers store milliseconds or Chromium's
/// microseconds) as milliseconds.
fn date_ms(value: Option<&str>) -> Option<u64> {
    let trimmed = value?.trim();
    if !trimmed.is_empty()
        && trimmed.bytes().all(|b| b.is_ascii_digit())
        && let Ok(raw) = trimmed.parse::<u64>()
    {
        if raw == 0 {
            return None;
        }
        let ms = if raw > 100_000_000_000_000 {
            raw / 1000
        } else if raw > 100_000_000_000 {
            raw
        } else {
            raw.saturating_mul(1000)
        };
        return (ms < 9_000_000_000_000_000).then_some(ms);
    }
    let seconds = trimmed.parse::<f64>().ok().filter(|seconds| *seconds > 0.0)?;
    let ms = if seconds > 1e14 {
        seconds / 1000.0
    } else if seconds > 1e11 {
        seconds
    } else {
        seconds * 1000.0
    };
    positive_f64_to_u64_trunc(ms)
}

/// HTML character references (the named ones files use and numeric
/// forms), then trimmed.
pub fn decode(text: &str) -> String {
    if !text.as_bytes().contains(&b'&') {
        return text.trim().to_string();
    }
    let mut result = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find('&') {
        let (head, tail) = rest.split_at(start);
        result.push_str(head);
        let window = tail.char_indices().take(12).find(|(_, c)| *c == ';').map(|(index, _)| index);
        let scalar = window.and_then(|end| tail.get(1..end)).and_then(entity_scalar);
        match (window, scalar) {
            (Some(end), Some(scalar)) => {
                result.push(scalar);
                rest = tail.get(end.saturating_add(1)..).unwrap_or("");
            }
            _ => {
                result.push('&');
                rest = tail.get(1..).unwrap_or("");
            }
        }
    }
    result.push_str(rest);
    let trimmed = result.trim();
    if trimmed.len() == result.len() { result } else { trimmed.to_string() }
}

fn entity_scalar(entity: &str) -> Option<char> {
    if entity.eq_ignore_ascii_case("amp") {
        Some('&')
    } else if entity.eq_ignore_ascii_case("lt") {
        Some('<')
    } else if entity.eq_ignore_ascii_case("gt") {
        Some('>')
    } else if entity.eq_ignore_ascii_case("quot") {
        Some('"')
    } else if entity.eq_ignore_ascii_case("apos") {
        Some('\'')
    } else if entity.eq_ignore_ascii_case("nbsp") {
        Some('\u{a0}')
    } else if let Some(hex) = entity.strip_prefix("#x").or_else(|| entity.strip_prefix("#X")) {
        u32::from_str_radix(hex, 16).ok().and_then(char::from_u32)
    } else {
        entity.strip_prefix('#').and_then(|digits| digits.parse().ok()).and_then(char::from_u32)
    }
}

// MARK: Writer

/// A profile's tree as a Netscape bookmark file.
pub fn write(tree: &Tree, bar_title: &str) -> String {
    let mut out = String::with_capacity(512);
    out.push_str(
        "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<!-- This is an automatically generated file.\n     It will be read and overwritten.\n     DO NOT EDIT! -->\n<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">\n<TITLE>Bookmarks</TITLE>\n<H1>Bookmarks</H1>\n<DL><p>\n    <DT><H3 PERSONAL_TOOLBAR_FOLDER=\"true\">",
    );
    push_escaped(&mut out, bar_title);
    out.push_str("</H3>\n    <DL><p>\n");
    append(tree, BOOKMARKS_BAR, 2, &mut out);
    out.push_str("    </DL><p>\n");
    append(tree, OTHER_BOOKMARKS, 1, &mut out);
    out.push_str("</DL><p>\n");
    out
}

fn push_indent(out: &mut String, depth: usize) {
    const SPACES: &str = "                                ";
    let mut rem = depth.saturating_mul(4);
    while rem > 0 {
        let take = rem.min(SPACES.len());
        out.push_str(SPACES.get(..take).unwrap_or_default());
        rem = rem.saturating_sub(take);
    }
}

fn push_u64(out: &mut String, mut value: u64) {
    let mut buf = [0_u8; 20];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add((value % 10) as u8);
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Ok(s) = std::str::from_utf8(buf.get(pos..).unwrap_or_default()) {
        out.push_str(s);
    }
}

fn append(tree: &Tree, parent: &str, depth: usize, out: &mut String) {
    for node in tree.children(parent) {
        let secs = node.created_ms / 1000;
        if node.kind == "folder" {
            push_indent(out, depth);
            out.push_str("<DT><H3 ADD_DATE=\"");
            push_u64(out, secs);
            out.push_str("\">");
            push_escaped(out, &node.title);
            out.push_str("</H3>\n");
            push_indent(out, depth);
            out.push_str("<DL><p>\n");
            if depth <= MAX_BOOKMARK_DEPTH {
                append(tree, &node.id, depth.saturating_add(1), out);
            }
            push_indent(out, depth);
            out.push_str("</DL><p>\n");
        } else if let Some(url) = &node.url {
            push_indent(out, depth);
            out.push_str("<DT><A HREF=\"");
            push_escaped(out, url);
            out.push_str("\" ADD_DATE=\"");
            push_u64(out, secs);
            out.push_str("\">");
            push_escaped(out, &node.title);
            out.push_str("</A>\n");
        }
    }
}

fn push_escaped(out: &mut String, text: &str) {
    let bytes = text.as_bytes();
    let mut start = 0usize;
    while let Some(rel) = bytes
        .get(start..)
        .and_then(|s| s.iter().position(|b| matches!(b, b'&' | b'<' | b'>' | b'"' | b'\n' | b'\r')))
    {
        let idx = start.saturating_add(rel);
        if let Some(chunk) = text.get(start..idx) {
            out.push_str(chunk);
        }
        match bytes.get(idx).copied() {
            Some(b'&') => out.push_str("&amp;"),
            Some(b'<') => out.push_str("&lt;"),
            Some(b'>') => out.push_str("&gt;"),
            Some(b'"') => out.push_str("&quot;"),
            Some(b'\n' | b'\r') => out.push(' '),
            _ => {}
        }
        start = idx.saturating_add(1);
    }
    if let Some(rest) = text.get(start..) {
        out.push_str(rest);
    }
}

#[path = "netscape_scanner.rs"]
mod scanner;
use scanner::{Scanner, Tag};
