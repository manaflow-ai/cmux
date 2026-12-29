//! Markdown → transcript rows. pulldown-cmark parses; this module turns
//! the event stream into styled, width-wrapped `Row`s: headings, emphasis,
//! inline code, links, nested bullet and numbered lists, block quotes,
//! rules, simple tables, and fenced code blocks highlighted by syntect
//! on a shaded background. Every row keeps its plain text for copying.

use super::render::Row;
use super::theme::Chrome;
use pulldown_cmark::{CodeBlockKind, Event, Options, Parser, Tag, TagEnd};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use std::sync::OnceLock;
use syntect::highlighting::{Theme, ThemeSet};
use syntect::parsing::SyntaxSet;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

const SPACES_256: &str = "                                                                                                                                                                                                                                                                ";

#[inline]
fn space_span(n: usize, style: Style) -> Span<'static> {
    if let Some(s) = SPACES_256.get(..n) {
        Span::styled(s, style)
    } else {
        Span::styled(" ".repeat(n), style)
    }
}

#[inline]
fn str_width(s: &str) -> usize {
    if s.bytes().all(|b| (0x20..=0x7e).contains(&b)) { s.len() } else { s.width() }
}

#[inline]
fn char_width(ch: char) -> usize {
    if (' '..='~').contains(&ch) { 1 } else { ch.width().unwrap_or(0) }
}

fn syntaxes() -> &'static SyntaxSet {
    static S: OnceLock<SyntaxSet> = OnceLock::new();
    S.get_or_init(SyntaxSet::load_defaults_newlines)
}

fn find_syntax(lang: &str) -> Option<&'static syntect::parsing::SyntaxReference> {
    static CACHE: OnceLock<std::sync::Mutex<std::collections::HashMap<String, Option<usize>>>> =
        OnceLock::new();
    if lang.is_empty() {
        return None;
    }
    let token = lang.split(|ch: char| !ch.is_alphanumeric()).next().unwrap_or(lang);
    let ss = syntaxes();
    let cache = CACHE.get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()));
    if let Ok(guard) = cache.lock()
        && let Some(idx_opt) = guard.get(token)
    {
        return idx_opt.and_then(|idx| ss.syntaxes().get(idx));
    }
    let found = ss.find_syntax_by_token(token);
    let idx_opt = found.and_then(|s| ss.syntaxes().iter().position(|x| std::ptr::eq(x, s)));
    if let Ok(mut guard) = cache.lock()
        && guard.len() < 128
    {
        guard.insert(token.to_owned(), idx_opt);
    }
    found
}

#[allow(clippy::expect_used, reason = "syntect loads a built-in non-empty theme set")]
fn theme(name: &str) -> &'static Theme {
    static T: OnceLock<ThemeSet> = OnceLock::new();
    let set = T.get_or_init(ThemeSet::load_defaults);
    set.themes.get(name).or_else(|| set.themes.values().next()).expect("syntect ships themes")
}

/// A styled inline fragment before wrapping.
type Frag = (String, Style);

/// Greedy word wrap over styled fragments. The first row gets `first`,
/// later rows `cont`, both drawn in `gutter_style`.
pub fn wrap_frags<'a>(
    frags: &'a [Frag],
    width: usize,
    first: &str,
    cont: &str,
    gutter_style: Style,
    item: usize,
    out: &mut Vec<Row>,
) {
    let width = width.max(4);
    let mut line: Vec<(&'a str, Style)> = Vec::new();
    let mut line_w = 0usize;
    let mut first_row = true;

    let flush = |line: &mut Vec<(&'a str, Style)>, first_row: &mut bool, out: &mut Vec<Row>| {
        // Trim a trailing space left by the break.
        while line.last().is_some_and(|(t, _)| *t == " ") {
            line.pop();
        }
        let prefix = if *first_row { first } else { cont };
        let body_bytes: usize = line.iter().map(|(t, _)| t.len()).sum();
        let mut text = String::with_capacity(prefix.len().saturating_add(body_bytes));
        text.push_str(prefix);

        // Coalesce adjacent slices sharing the exact same Style into one Span.
        let mut spans: Vec<Span<'static>> = Vec::with_capacity(4);
        spans.push(Span::styled(prefix.to_owned(), gutter_style));
        let mut run_text = String::new();
        let mut run_style: Option<Style> = None;
        for (t, s) in line.drain(..) {
            text.push_str(t);
            if run_style == Some(s) {
                run_text.push_str(t);
            } else {
                if let Some(prev) = run_style.replace(s) {
                    spans.push(Span::styled(std::mem::take(&mut run_text), prev));
                }
                run_text.push_str(t);
            }
        }
        if let Some(prev) = run_style {
            spans.push(Span::styled(run_text, prev));
        }
        out.push(Row { line: Line::from(spans), text, item, toggle: None });
        *first_row = false;
    };

    let mut push_token = |word: &'a str, style: Style| {
        if word == " " {
            if line_w == 0 {
                return; // no leading spaces after a break
            }
            if line_w.saturating_add(1) > width {
                flush(&mut line, &mut first_row, out);
                line_w = 0;
                return;
            }
            line.push((" ", style));
            line_w = line_w.saturating_add(1);
            return;
        }
        let ww = str_width(word);
        if line_w.saturating_add(ww) > width && line_w > 0 {
            flush(&mut line, &mut first_row, out);
            line_w = 0;
        }
        if ww > width {
            // Hard-split a word longer than the row using borrowed UTF-8 sub-slices.
            let mut chunk_start = 0usize;
            let mut cw = 0usize;
            for (idx, ch) in word.char_indices() {
                let w = char_width(ch);
                if cw.saturating_add(w) > width {
                    if let Some(chunk) = word.get(chunk_start..idx) {
                        line.push((chunk, style));
                    }
                    flush(&mut line, &mut first_row, out);
                    chunk_start = idx;
                    cw = 0;
                }
                cw = cw.saturating_add(w);
            }
            if let Some(tail) = word.get(chunk_start..) {
                line.push((tail, style));
            }
            line_w = cw;
            return;
        }
        line.push((word, style));
        line_w = line_w.saturating_add(ww);
    };

    // Stream borrowed word and space slices directly without intermediate String allocations.
    for (text, style) in frags {
        let mut rest = text.as_str();
        while let Some(sp) = rest.as_bytes().iter().position(|&b| b == b' ') {
            if sp > 0
                && let Some(word) = rest.get(..sp)
            {
                push_token(word, *style);
            }
            push_token(" ", *style);
            rest = rest.get(sp.saturating_add(1)..).unwrap_or_default();
        }
        if !rest.is_empty() {
            push_token(rest, *style);
        }
    }

    if !line.is_empty() || first_row {
        flush(&mut line, &mut first_row, out);
    }
}

/// Push a highlighted token slice onto `spans`, truncating with `…` if `used` would exceed `max_used`.
/// Returns `true` if the line hit the width limit and callers should stop.
fn push_code_piece(
    s: &str,
    st: Style,
    max_used: usize,
    width: usize,
    used: &mut usize,
    spans: &mut Vec<Span<'static>>,
) -> bool {
    let sw = str_width(s);
    if used.saturating_add(sw) <= max_used {
        if !s.is_empty() {
            spans.push(Span::styled(s.to_owned(), st));
            *used = used.saturating_add(sw);
        }
        return false;
    }
    let mut end_idx = 0usize;
    for (idx, ch) in s.char_indices() {
        let w = char_width(ch);
        if used.saturating_add(w) > max_used {
            let mut piece = String::with_capacity(end_idx.saturating_add(3));
            if let Some(head) = s.get(..end_idx) {
                piece.push_str(head);
            }
            piece.push('…');
            spans.push(Span::styled(piece, st));
            *used = width;
            return true;
        }
        end_idx = idx.saturating_add(ch.len_utf8());
        *used = used.saturating_add(w);
    }
    if let Some(head) = s.get(..end_idx)
        && !head.is_empty()
    {
        spans.push(Span::styled(head.to_owned(), st));
    }
    false
}

/// A fenced code block: one row per line on the code background, cut
/// (not wrapped) at the width, highlighted when the language is known.
fn code_rows(
    code: &str,
    lang: &str,
    width: usize,
    indent: &str,
    c: &Chrome,
    item: usize,
    out: &mut Vec<Row>,
) {
    let width = width.max(4);
    let max_used = width.saturating_sub(1);
    let bg = Style::default().bg(c.code_bg);
    let ss = syntaxes();
    let syntax = find_syntax(lang);
    let mut hl = syntax.map(|s| syntect::easy::HighlightLines::new(s, theme(c.code_theme)));
    let indent_space = format!("{indent} ");
    if !lang.is_empty() {
        let label = format!("{indent_space}{lang}");
        let pad = width.saturating_sub(str_width(&label));
        out.push(Row {
            line: Line::from(vec![
                Span::styled(label.clone(), bg.fg(c.status_dim_fg)),
                space_span(pad, bg),
            ]),
            text: label,
            item,
            toggle: None,
        });
    }
    let mut line_nl = String::new();
    let plain_fg = bg.fg(c.code_fg);
    for raw in code.lines() {
        let mut spans: Vec<Span<'static>> = Vec::with_capacity(8);
        spans.push(Span::styled(indent_space.clone(), bg));
        let mut used = 1usize;
        match hl.as_mut() {
            Some(h) => {
                line_nl.clear();
                line_nl.push_str(raw);
                line_nl.push('\n');
                match h.highlight_line(&line_nl, ss) {
                    Ok(v) => {
                        for (st, s) in v {
                            let s = s.trim_end_matches('\n');
                            let style = bg.fg(Color::Rgb(
                                st.foreground.r,
                                st.foreground.g,
                                st.foreground.b,
                            ));
                            if push_code_piece(s, style, max_used, width, &mut used, &mut spans) {
                                break;
                            }
                        }
                    }
                    Err(_) => {
                        let _ =
                            push_code_piece(raw, plain_fg, max_used, width, &mut used, &mut spans);
                    }
                }
            }
            None => {
                let _ = push_code_piece(raw, plain_fg, max_used, width, &mut used, &mut spans);
            }
        }
        // Pad to the full width so the block reads as one shaded panel.
        if used < width {
            spans.push(space_span(width.saturating_sub(used), bg));
        }
        let mut text = String::with_capacity(indent_space.len().saturating_add(raw.len()));
        text.push_str(&indent_space);
        text.push_str(raw);
        out.push(Row { line: Line::from(spans), text, item, toggle: None });
    }
}

/// Render markdown into rows. `indent` is the left gutter every row gets;
/// `base` styles plain text. Spacing follows Codex's renderer: one blank
/// row between blocks (paragraphs, headings, lists, code, quotes, rules),
/// list items kept together, `- ` bullets indented four columns per level,
/// `N. ` for ordered lists. Styles: h1 bold underlined, h2 bold, h3 bold
/// italic, h4+ italic, code cyan, links cyan underlined, quotes green.
pub fn render(
    text: &str,
    width: usize,
    indent: &str,
    base: Style,
    c: &Chrome,
    item: usize,
    out: &mut Vec<Row>,
) {
    let opts = Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TABLES | Options::ENABLE_TASKLISTS;
    let parser = Parser::new_ext(text, opts);
    let gutter = Style::default();
    let indent_w = str_width(indent);
    let mut frags: Vec<Frag> = Vec::new();
    let mut styles: Vec<Style> = vec![base];
    // Each list level: ordered counter.
    let mut lists: Vec<Option<u64>> = Vec::new();
    let mut item_first_prefix: Option<String> = None;
    let mut quote = 0usize;
    let mut code: Option<(String, String)> = None; // (lang, text)
    let mut in_table = false;
    let mut table_row: Vec<String> = Vec::new();
    let mut cell = String::new();
    let mut link_url: Option<String> = None;
    let mut link_text = String::new();
    // A block just ended: the next block gets a blank row first.
    let mut needs_blank = false;
    let start_len = out.len();

    let cur = |styles: &Vec<Style>| *styles.last().unwrap_or(&base);
    let blank = |out: &mut Vec<Row>, needs_blank: &mut bool| {
        if *needs_blank && out.len() > start_len {
            out.push(Row { line: Line::from(""), text: String::new(), item, toggle: None });
        }
        *needs_blank = false;
    };
    let flush_para = |frags: &mut Vec<Frag>,
                      item_first_prefix: &mut Option<String>,
                      lists: &Vec<Option<u64>>,
                      quote: usize,
                      out: &mut Vec<Row>| {
        if frags.is_empty() {
            return;
        }
        let marker = item_first_prefix.take();
        let list_spaces = if lists.is_empty() {
            0usize
        } else {
            lists.len().max(1).saturating_sub(1).saturating_mul(4)
        };
        if quote == 0 && list_spaces == 0 && marker.is_none() {
            let inner_w = width.saturating_sub(indent_w);
            wrap_frags(
                frags,
                inner_w.max(8),
                indent,
                indent,
                gutter.fg(c.status_dim_fg),
                item,
                out,
            );
            frags.clear();
            return;
        }
        let mut first = String::with_capacity(
            indent
                .len()
                .saturating_add(quote.saturating_mul(4))
                .saturating_add(list_spaces)
                .saturating_add(marker.as_ref().map_or(0, String::len)),
        );
        first.push_str(indent);
        for _ in 0..quote {
            first.push_str("│ ");
        }
        let q_end = first.len();
        for _ in 0..list_spaces {
            first.push(' ');
        }
        if let Some(m) = marker.as_deref() {
            first.push_str(m);
        }
        let first_w = str_width(&first);
        let q_w = quote.saturating_mul(2);
        let cont_spaces = first_w.saturating_sub(indent_w.saturating_add(q_w));
        let mut cont = String::with_capacity(q_end.saturating_add(cont_spaces));
        if let Some(iq) = first.get(..q_end) {
            cont.push_str(iq);
        }
        for _ in 0..cont_spaces {
            cont.push(' ');
        }
        let inner_w = width.saturating_sub(first_w);
        wrap_frags(frags, inner_w.max(8), &first, &cont, gutter.fg(c.status_dim_fg), item, out);
        frags.clear();
    };

    for ev in parser {
        match ev {
            Event::Start(tag) => match tag {
                Tag::Paragraph if (lists.is_empty() || item_first_prefix.is_none()) => {
                    blank(out, &mut needs_blank);
                }
                Tag::Heading { level, .. } => {
                    blank(out, &mut needs_blank);
                    let st = match level as u8 {
                        1 => base.add_modifier(Modifier::BOLD | Modifier::UNDERLINED),
                        2 => base.add_modifier(Modifier::BOLD),
                        3 => base.add_modifier(Modifier::BOLD | Modifier::ITALIC),
                        _ => base.add_modifier(Modifier::ITALIC),
                    };
                    styles.push(st);
                }
                Tag::BlockQuote(_) => {
                    blank(out, &mut needs_blank);
                    quote = quote.saturating_add(1);
                    styles.push(cur(&styles).fg(Color::Green));
                }
                Tag::CodeBlock(kind) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    blank(out, &mut needs_blank);
                    let lang = match kind {
                        CodeBlockKind::Fenced(l) => l.to_string(),
                        CodeBlockKind::Indented => String::new(),
                    };
                    code = Some((lang, String::new()));
                }
                Tag::List(start) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    if lists.is_empty() {
                        blank(out, &mut needs_blank);
                    }
                    lists.push(start);
                }
                Tag::Item => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    let marker = match lists.last_mut() {
                        Some(Some(n)) => {
                            let m = format!("{n}. ");
                            *n = n.saturating_add(1);
                            m
                        }
                        _ => "- ".to_owned(),
                    };
                    item_first_prefix = Some(marker);
                }
                Tag::Emphasis => styles.push(cur(&styles).add_modifier(Modifier::ITALIC)),
                Tag::Strong => styles.push(cur(&styles).add_modifier(Modifier::BOLD)),
                Tag::Strikethrough => styles.push(cur(&styles).add_modifier(Modifier::CROSSED_OUT)),
                Tag::Link { dest_url, .. } => {
                    styles.push(cur(&styles).fg(c.link_fg).add_modifier(Modifier::UNDERLINED));
                    link_url = Some(dest_url.to_string());
                    link_text.clear();
                }
                Tag::Table(_) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    blank(out, &mut needs_blank);
                    in_table = true;
                }
                Tag::TableHead | Tag::TableRow => table_row.clear(),
                Tag::TableCell => cell.clear(),
                _ => {}
            },
            Event::End(tag) => match tag {
                TagEnd::Paragraph => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    // Inside a list, items stay together; after the list a blank follows.
                    needs_blank = lists.is_empty();
                }
                TagEnd::Heading(_) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    styles.pop();
                    needs_blank = true;
                }
                TagEnd::BlockQuote(_) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    quote = quote.saturating_sub(1);
                    styles.pop();
                    needs_blank = true;
                }
                TagEnd::CodeBlock => {
                    if let Some((lang, text)) = code.take() {
                        code_rows(&text, &lang, width, indent, c, item, out);
                    }
                    needs_blank = true;
                }
                TagEnd::List(_) => {
                    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                    lists.pop();
                    needs_blank = lists.is_empty();
                }
                TagEnd::Item => flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out),
                TagEnd::Link => {
                    styles.pop();
                    // Keep the URL visible after the text unless the text is the URL.
                    if let Some(url) = link_url.take()
                        && link_text.trim() != url.trim()
                        && !url.is_empty()
                    {
                        frags.push((format!(" ({url})"), base.fg(c.status_dim_fg)));
                    }
                }
                TagEnd::Emphasis | TagEnd::Strong | TagEnd::Strikethrough => {
                    styles.pop();
                }
                TagEnd::TableCell => table_row.push(std::mem::take(&mut cell)),
                TagEnd::TableHead | TagEnd::TableRow => {
                    let text = format!("{indent}{}", table_row.join("  │  "));
                    let style = if matches!(tag, TagEnd::TableHead) {
                        base.add_modifier(Modifier::BOLD)
                    } else {
                        base
                    };
                    out.push(Row {
                        line: Line::from(Span::styled(text.clone(), style)),
                        text,
                        item,
                        toggle: None,
                    });
                }
                TagEnd::Table => {
                    in_table = false;
                    needs_blank = true;
                }
                _ => {}
            },
            Event::Text(t) => {
                if let Some((_, buf)) = code.as_mut() {
                    buf.push_str(&t);
                } else if in_table {
                    cell.push_str(&t);
                } else {
                    if link_url.is_some() {
                        link_text.push_str(&t);
                    }
                    frags.push((t.to_string(), cur(&styles)));
                }
            }
            Event::Code(t) => {
                if in_table {
                    cell.push_str(&t);
                } else {
                    frags.push((format!(" {t} "), cur(&styles).bg(c.code_bg).fg(c.code_fg)));
                }
            }
            Event::SoftBreak => {
                if in_table {
                    cell.push(' ');
                } else {
                    frags.push((" ".into(), cur(&styles)));
                }
            }
            Event::HardBreak => {
                flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
            }
            Event::Rule => {
                flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
                blank(out, &mut needs_blank);
                let text = format!("{indent}———");
                out.push(Row {
                    line: Line::from(Span::styled(text.clone(), base.fg(c.status_dim_fg))),
                    text,
                    item,
                    toggle: None,
                });
                needs_blank = true;
            }
            Event::TaskListMarker(done) => {
                frags.push((if done { "[x] " } else { "[ ] " }.into(), cur(&styles)));
            }
            _ => {}
        }
    }
    flush_para(&mut frags, &mut item_first_prefix, &lists, quote, out);
    if let Some((lang, text)) = code.take() {
        code_rows(&text, &lang, width, indent, c, item, out);
    }
}

#[cfg(test)]
mod perf_tests {
    use super::*;

    #[test]
    fn wrap_frags_coalesces_same_style_and_hard_splits_long_words() {
        let base = Style::default();
        let bold = base.add_modifier(Modifier::BOLD);
        let frags = vec![
            ("hello world ".to_owned(), base),
            ("bold words".to_owned(), bold),
            (" superlongunbrokenword1234567890".to_owned(), base),
        ];
        let mut rows = Vec::new();
        wrap_frags(&frags, 16, "> ", "  ", base, 0, &mut rows);
        assert!(rows.len() >= 3);
        assert_eq!(rows[0].text, "> hello world bold");
        for r in &rows {
            let joined: String = r.line.spans.iter().map(|s| s.content.as_ref()).collect();
            assert_eq!(joined, r.text);
        }
    }
}
