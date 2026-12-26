//! CommonMark inline parsing: code spans, escapes, entities, autolinks (angle and GFM extended,
//! recognised before emphasis so `_` in a URL is never emphasis), links and images with the
//! bracket stack, then emphasis and strikethrough with the delimiter-run algorithm (flanking
//! rules, rule of 3, openers bottom).
//!
//! Operates directly on UTF-8 `&str` bytes with zero `Vec<char>` allocation, a 12-byte `Copy`
//! `Node` arena backed by source slices and a single reusable overflow `arena: String`, O(1)
//! commutative emphasis mark counts stored in a stable `delims` pool indexed by `delim_stack`,
//! and LUT-accelerated plain-run and flanking scans.

use std::borrow::Cow;
use std::cell::RefCell;

use crate::chars::{is_ascii_punct_byte, is_ws};
use crate::inline_fast::{
    TextRef, closing_ticks_tracked_bytes, find_byte, flank_after, flank_before, is_inline_special,
    is_plain_inline, push_arena, run_bytes, scan_plain_end, trim_line_ends,
};
use crate::inline_flatten::{flatten, plain};
use crate::inline_pieces::{
    angle_autolink, email_autolink, entity, extended_autolink, inline_link_tail, prev_char,
    strip_code_space_bounds,
};
use crate::{LinkPolicy, Refs, Text, sanitize_str};

/// Auxiliary payload for rare autolink and image nodes so `Node` stays 12 bytes.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Extra {
    pub(crate) text: TextRef,
    pub(crate) link: TextRef,
    pub(crate) src: TextRef,
}

/// Compact 12-byte `Copy` inline node (zero heap allocation, zero `Drop` glue).
#[derive(Clone, Copy, Debug)]
pub(crate) enum Node {
    Text(TextRef),
    Code(TextRef),
    /// Index into `extras` (`text` + `link`).
    Autolink(u32),
    /// Index into `extras` (`text` + optional `link` + `src`).
    Image(u32),
    /// Index into the append-only `delims` pool.
    Delim(u32),
    LinkOpen(TextRef),
    LinkClose,
    Br,
}

/// Emphasis or strikethrough delimiter run stored in the append-only `delims` pool.
/// Mark counts are commutative:
/// - for `*`/`_`: `*_a` = `EMPHASIS` count, `*_b` = `STRONG` count
/// - for `~`: `*_b` = `STRIKE` count
#[derive(Clone, Copy, Debug)]
pub(crate) struct Delim {
    pub(crate) ch: u8,
    pub(crate) can_open: bool,
    pub(crate) can_close: bool,
    pub(crate) count: u32,
    pub(crate) orig: u32,
    pub(crate) open_a: u32,
    pub(crate) open_b: u32,
    pub(crate) close_a: u32,
    pub(crate) close_b: u32,
}

#[derive(Clone, Copy, Debug)]
struct Bracket {
    node: usize,
    image: bool,
    active: bool,
    delim_bottom: usize,
    pos: usize,
}

/// Pending plain text buffer: stays a zero-copy source slice `s[a..b]` until a mutation
/// (escape, entity, or soft-break space) forces materialization into `arena`.
#[derive(Clone, Copy, Debug)]
enum Pending {
    Empty,
    Slice(usize, usize),
    Arena(usize),
}

impl Pending {
    #[inline(always)]
    fn push_src(&mut self, start: usize, end: usize, s: &str, arena: &mut String) {
        if start >= end {
            return;
        }
        match *self {
            Pending::Empty => *self = Pending::Slice(start, end),
            Pending::Slice(a, b) if b == start => *self = Pending::Slice(a, end),
            Pending::Slice(a, b) => {
                let ar_start = arena.len();
                arena.push_str(s.get(a..b).unwrap_or_default());
                arena.push_str(s.get(start..end).unwrap_or_default());
                *self = Pending::Arena(ar_start);
            }
            Pending::Arena(_) => {
                arena.push_str(s.get(start..end).unwrap_or_default());
            }
        }
    }

    #[inline(always)]
    fn push_char(&mut self, c: char, s: &str, arena: &mut String) {
        match *self {
            Pending::Empty => {
                let ar_start = arena.len();
                arena.push(c);
                *self = Pending::Arena(ar_start);
            }
            Pending::Slice(a, b) => {
                let ar_start = arena.len();
                arena.push_str(s.get(a..b).unwrap_or_default());
                arena.push(c);
                *self = Pending::Arena(ar_start);
            }
            Pending::Arena(_) => {
                arena.push(c);
            }
        }
    }

    #[inline(always)]
    fn as_str<'a>(&self, s: &'a str, arena: &'a str) -> &'a str {
        match *self {
            Pending::Empty => "",
            Pending::Slice(a, b) => s.get(a..b).unwrap_or_default(),
            Pending::Arena(start) => arena.get(start..).unwrap_or_default(),
        }
    }

    #[inline(always)]
    fn flush(&mut self, nodes: &mut Vec<Node>, arena_len: usize) {
        match *self {
            Pending::Empty => {}
            Pending::Slice(a, b) => {
                if b > a {
                    nodes.push(Node::Text(TextRef::src(a, b)));
                }
                *self = Pending::Empty;
            }
            Pending::Arena(start) => {
                if arena_len > start {
                    nodes.push(Node::Text(TextRef::arena(start, arena_len)));
                }
                *self = Pending::Empty;
            }
        }
    }
}

/// Reusable scratch buffers for `inline::parse` (100% safe Rust, zero `unsafe`, bounded
/// retained capacity so large inputs never hoard memory).
#[derive(Default)]
struct InlineScratch {
    nodes: Vec<Node>,
    delims: Vec<Delim>,
    delim_stack: Vec<u32>,
    extras: Vec<Extra>,
    brackets: Vec<Bracket>,
    links: Vec<TextRef>,
    arena: String,
}

impl InlineScratch {
    fn clear(&mut self) {
        self.nodes.clear();
        self.delims.clear();
        self.delim_stack.clear();
        self.extras.clear();
        self.brackets.clear();
        self.links.clear();
        self.arena.clear();
    }

    fn trim_if_huge(&mut self) {
        if self.nodes.capacity() > 32_768 {
            self.nodes = Vec::new();
        }
        if self.delims.capacity() > 16_384 {
            self.delims = Vec::new();
        }
        if self.delim_stack.capacity() > 16_384 {
            self.delim_stack = Vec::new();
        }
        if self.extras.capacity() > 4_096 {
            self.extras = Vec::new();
        }
        if self.brackets.capacity() > 4_096 {
            self.brackets = Vec::new();
        }
        if self.links.capacity() > 1_024 {
            self.links = Vec::new();
        }
        if self.arena.capacity() > 65_536 {
            self.arena = String::new();
        }
    }
}

thread_local! {
    static INLINE_SCRATCH: RefCell<InlineScratch> = RefCell::new(InlineScratch::default());
}

pub(crate) fn parse_owned(
    s: String,
    breaks: bool,
    refs: Option<&Refs>,
    policy: &dyn LinkPolicy,
) -> Text {
    if is_plain_inline(&s) {
        return Text { string: s, spans: Vec::new() };
    }
    parse(&s, breaks, refs, policy)
}

pub(crate) fn parse(s: &str, breaks: bool, refs: Option<&Refs>, policy: &dyn LinkPolicy) -> Text {
    if is_plain_inline(s) {
        return Text { string: s.to_owned(), spans: Vec::new() };
    }
    INLINE_SCRATCH.with(|cell| {
        if let Ok(mut scratch) = cell.try_borrow_mut() {
            scratch.clear();
            let out = parse_with_scratch(s, breaks, refs, policy, &mut scratch);
            scratch.trim_if_huge();
            out
        } else {
            let mut scratch = InlineScratch::default();
            parse_with_scratch(s, breaks, refs, policy, &mut scratch)
        }
    })
}

fn parse_with_scratch(
    s: &str,
    breaks: bool,
    refs: Option<&Refs>,
    policy: &dyn LinkPolicy,
    scratch: &mut InlineScratch,
) -> Text {
    let bytes = s.as_bytes();
    let mut all_ascii = s.is_ascii();
    let nodes = &mut scratch.nodes;
    let delims = &mut scratch.delims;
    let delim_stack = &mut scratch.delim_stack;
    let extras = &mut scratch.extras;
    let brackets = &mut scratch.brackets;
    let arena = &mut scratch.arena;
    let mut pending = Pending::Empty;
    let mut unclosed_ticks_mask: u64 = 0;
    let mut max_remaining_tick: usize = usize::MAX;
    // Where an escaped backtick split a run ("\\" then two or more backticks): the run the parser
    // sees there is shorter than the raw run the unclosed-length cache counted, so the cache
    // cannot rule out its closer and it scans.
    let mut split_run_at: Option<usize> = None;
    let mut has_closer = false;
    let mut has_newline = false;
    let mut any_styled = false;
    let mut i = 0usize;

    while let Some(&b) = bytes.get(i) {
        if !is_inline_special(b) {
            let end = scan_plain_end(bytes, i);
            pending.push_src(i, end, s, arena);
            i = end;
            continue;
        }
        match b {
            b'\\' => {
                if let Some(&nb) = bytes.get(i.saturating_add(1)) {
                    if nb < 0x80 && is_ascii_punct_byte(nb) {
                        if nb == b'`' {
                            split_run_at = Some(i.saturating_add(2));
                        }
                        any_styled = true;
                        pending.push_char(char::from(nb), s, arena);
                        i = i.saturating_add(2);
                        continue;
                    }
                    if nb == b'\n' {
                        pending.flush(nodes, arena.len());
                        nodes.push(Node::Br);
                        has_newline = true;
                        any_styled = true;
                        i = i.saturating_add(2);
                        continue;
                    }
                }
                pending.push_src(i, i.saturating_add(1), s, arena);
                i = i.saturating_add(1);
            }
            b'`' => {
                let n = run_bytes(bytes, i, b'`');
                let from = i.saturating_add(n);
                let known_unclosed = split_run_at != Some(i)
                    && (n > max_remaining_tick
                        || (n <= 64 && (unclosed_ticks_mask & (1u64 << n.saturating_sub(1))) != 0));
                let found = if known_unclosed {
                    None
                } else {
                    match closing_ticks_tracked_bytes(bytes, from, n) {
                        Ok(end) => Some(end),
                        Err((seen_twice_mask, max_seen_twice)) => {
                            unclosed_ticks_mask |= !seen_twice_mask;
                            max_remaining_tick = max_remaining_tick.min(max_seen_twice);
                            None
                        }
                    }
                };
                if let Some(end) = found {
                    pending.flush(nodes, arena.len());
                    let raw = s.get(from..end).unwrap_or_default();
                    let text_ref = if find_byte(raw.as_bytes(), b'\n').is_some() {
                        let ar_start = arena.len();
                        for (idx, part) in raw.split('\n').enumerate() {
                            if idx > 0 {
                                arena.push(' ');
                            }
                            arena.push_str(part);
                        }
                        let ar_end = arena.len();
                        let (lo, hi) = strip_code_space_bounds(
                            arena.get(ar_start..ar_end).unwrap_or_default(),
                        );
                        TextRef::arena(ar_start.saturating_add(lo), ar_start.saturating_add(hi))
                    } else {
                        let (lo, hi) = strip_code_space_bounds(raw);
                        TextRef::src(from.saturating_add(lo), from.saturating_add(hi))
                    };
                    any_styled = true;
                    nodes.push(Node::Code(text_ref));
                    i = end.saturating_add(n);
                } else {
                    pending.push_src(i, from, s, arena);
                    i = from;
                }
            }
            b'&' => {
                if let Some((rep, byte_len)) = entity(s, i) {
                    if !rep.is_ascii() {
                        all_ascii = false;
                    }
                    if rep == '\n' {
                        has_newline = true;
                    }
                    any_styled = true;
                    pending.push_char(rep, s, arena);
                    i = i.saturating_add(byte_len);
                } else {
                    pending.push_src(i, i.saturating_add(1), s, arena);
                    i = i.saturating_add(1);
                }
            }
            b'<' => {
                // An autolink whose URL the policy refuses stays literal text, brackets included.
                if let Some((body_range, is_mailto, byte_len)) = angle_autolink(s, i) {
                    let body = s.get(body_range.0..body_range.1).unwrap_or_default();
                    let label_ref = TextRef::src(body_range.0, body_range.1);
                    if is_mailto {
                        let mailto = format!("mailto:{body}");
                        if let Some(safe) = sanitize_str(policy, &mailto) {
                            pending.flush(nodes, arena.len());
                            let link = push_arena(arena, safe);
                            let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                            extras.push(Extra { text: label_ref, link, src: TextRef::NONE });
                            any_styled = true;
                            nodes.push(Node::Autolink(idx));
                            i = i.saturating_add(byte_len);
                            continue;
                        }
                    } else if let Some(safe) = sanitize_str(policy, body) {
                        let off = (safe.as_ptr() as usize).saturating_sub(s.as_ptr() as usize);
                        let link = TextRef::src(off, off.saturating_add(safe.len()));
                        pending.flush(nodes, arena.len());
                        let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                        extras.push(Extra { text: label_ref, link, src: TextRef::NONE });
                        any_styled = true;
                        nodes.push(Node::Autolink(idx));
                        i = i.saturating_add(byte_len);
                        continue;
                    }
                }
                pending.push_src(i, i.saturating_add(1), s, arena);
                i = i.saturating_add(1);
            }
            b'\n' => {
                pending.flush(nodes, arena.len());
                any_styled = true;
                if breaks {
                    nodes.push(Node::Br);
                    has_newline = true;
                } else {
                    pending.push_char(' ', s, arena);
                }
                i = i.saturating_add(1);
                while matches!(bytes.get(i), Some(&b' ' | &b'\t')) {
                    i = i.saturating_add(1);
                }
            }
            b'*' | b'_' | b'~' => {
                let n = run_bytes(bytes, i, b);
                if b == b'~' && n > 2 {
                    pending.push_src(i, i.saturating_add(n), s, arena);
                    i = i.saturating_add(n);
                    continue;
                }
                let (b_ws, b_p) = flank_before(s, i);
                let (a_ws, a_p) = flank_after(s, i.saturating_add(n));
                let left = !a_ws && (!a_p || b_ws || b_p);
                let right = !b_ws && (!b_p || a_ws || a_p);
                let (mut can_open, mut can_close) = (left, right);
                if b == b'_' {
                    can_open = left && (!right || b_p);
                    can_close = right && (!left || a_p);
                }
                if !(can_open || can_close) {
                    // Non-flanking runs still flush pending text (preserving email_autolink
                    // local-part boundaries), without pushing a Delim entry.
                    pending.flush(nodes, arena.len());
                    nodes.push(Node::Text(TextRef::src(i, i.saturating_add(n))));
                    i = i.saturating_add(n);
                    continue;
                }
                pending.flush(nodes, arena.len());
                has_closer |= can_close;
                let count = u32::try_from(n).unwrap_or(u32::MAX);
                let d_idx = u32::try_from(delims.len()).unwrap_or(u32::MAX);
                delims.push(Delim {
                    ch: b,
                    can_open,
                    can_close,
                    count,
                    orig: count,
                    open_a: 0,
                    open_b: 0,
                    close_a: 0,
                    close_b: 0,
                });
                delim_stack.push(d_idx);
                nodes.push(Node::Delim(d_idx));
                i = i.saturating_add(n);
            }
            b'!' if bytes.get(i.saturating_add(1)) == Some(&b'[') => {
                pending.flush(nodes, arena.len());
                nodes.push(Node::Text(TextRef::src(i, i.saturating_add(2))));
                let node = nodes.len().saturating_sub(1);
                let pos = i.saturating_add(2);
                brackets.push(Bracket {
                    node,
                    image: true,
                    active: true,
                    delim_bottom: delim_stack.len(),
                    pos,
                });
                i = pos;
            }
            b'[' => {
                pending.flush(nodes, arena.len());
                nodes.push(Node::Text(TextRef::src(i, i.saturating_add(1))));
                let node = nodes.len().saturating_sub(1);
                let pos = i.saturating_add(1);
                brackets.push(Bracket {
                    node,
                    image: false,
                    active: true,
                    delim_bottom: delim_stack.len(),
                    pos,
                });
                i = pos;
            }
            b']' => {
                let Some(br) = brackets.pop().filter(|br| br.active) else {
                    pending.push_src(i, i.saturating_add(1), s, arena);
                    i = i.saturating_add(1);
                    continue;
                };
                pending.flush(nodes, arena.len());
                let mut dest: Option<Cow<'_, str>> = None;
                let mut end = i.saturating_add(1);
                if let Some((d, e)) = inline_link_tail(s, i.saturating_add(1)) {
                    dest = Some(d);
                    end = e;
                } else if let Some(refs) = refs
                    && !refs.is_empty()
                {
                    // [text][label], [text][], [text]
                    let inner = s.get(br.pos..i.max(br.pos)).unwrap_or_default();
                    let label_from = i.saturating_add(2);
                    let close = bytes
                        .get(label_from..)
                        .and_then(|t| find_byte(t, b']'))
                        .map(|p| p.saturating_add(label_from));
                    if bytes.get(i.saturating_add(1)) == Some(&b'[')
                        && let Some(close) = close
                    {
                        let label = s.get(label_from..close).unwrap_or_default();
                        let key = Refs::normalize(if label.is_empty() { inner } else { label });
                        if let Some(r) = refs.get(&key) {
                            dest = Some(Cow::Borrowed(r.0.as_str()));
                            end = close.saturating_add(1);
                        }
                    } else if let Some(r) = refs.get(&Refs::normalize(inner)) {
                        dest = Some(Cow::Borrowed(r.0.as_str()));
                    }
                }
                let Some(dest) = dest else {
                    pending.push_src(i, i.saturating_add(1), s, arena);
                    i = i.saturating_add(1);
                    continue;
                };
                any_styled = true;
                // Emphasis inside the link text, then pop all inner delimiters so they cannot
                // pair with delimiters outside the link.
                if delim_stack.len().saturating_sub(br.delim_bottom) >= 2 && has_closer {
                    process_emphasis(delims, delim_stack, br.delim_bottom);
                }
                delim_stack.truncate(br.delim_bottom);
                let s_start = s.as_ptr() as usize;
                let s_end = s_start.saturating_add(s.len());
                let safe_ref = sanitize_str(policy, &dest).map(|safe| {
                    let p = safe.as_ptr() as usize;
                    if p >= s_start && p.saturating_add(safe.len()) <= s_end {
                        let off = p.saturating_sub(s_start);
                        TextRef::src(off, off.saturating_add(safe.len()))
                    } else {
                        push_arena(arena, safe)
                    }
                });
                if br.image {
                    // Never loaded: the text "[Image: alt]", a link when the URL is allowed. The
                    // source goes to the host's image provider only.
                    let alt = plain(
                        nodes.get(br.node.saturating_add(1)..).unwrap_or_default(),
                        delims,
                        extras,
                        s,
                        arena,
                    );
                    let placeholder = policy.image_placeholder(&alt);
                    if !placeholder.is_ascii() {
                        all_ascii = false;
                    }
                    if placeholder.as_bytes().contains(&b'\n') {
                        has_newline = true;
                    }
                    let ph_ref = push_arena(arena, &placeholder);
                    let src_ref = push_arena(arena, &dest);
                    let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                    extras.push(Extra {
                        text: ph_ref,
                        link: safe_ref.unwrap_or(TextRef::NONE),
                        src: src_ref,
                    });
                    nodes.truncate(br.node);
                    nodes.push(Node::Image(idx));
                    brackets.retain(|x| x.node <= br.node);
                } else {
                    // A refused URL: the link text stays, as plain text (no link, no target).
                    if let Some(safe) = safe_ref {
                        if let Some(n) = nodes.get_mut(br.node) {
                            *n = Node::LinkOpen(safe);
                        }
                        nodes.push(Node::LinkClose);
                    } else if let Some(n) = nodes.get_mut(br.node) {
                        *n = Node::Text(TextRef::EMPTY);
                    }
                    // No links inside links (a refused link is still a link for this rule).
                    brackets.retain(|x| x.node <= br.node);
                    for x in brackets.iter_mut() {
                        if !x.image {
                            x.active = false;
                        }
                    }
                }
                i = end;
            }
            b'w' | b'W' | b'h' | b'H' => {
                // GFM extended autolinks at a word start: www., http://, https://.
                if prev_char(s, i)
                    .is_none_or(|p| is_ws(p) || matches!(p, '(' | '*' | '_' | '~' | '"' | '\''))
                    && let Some((prefix, byte_len)) = extended_autolink(s, i)
                {
                    let shown_end = i.saturating_add(byte_len);
                    let shown = s.get(i..shown_end).unwrap_or_default();
                    if prefix.is_empty() {
                        if let Some(safe) = sanitize_str(policy, shown) {
                            let off = (safe.as_ptr() as usize).saturating_sub(s.as_ptr() as usize);
                            let link = TextRef::src(off, off.saturating_add(safe.len()));
                            pending.flush(nodes, arena.len());
                            let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                            extras.push(Extra {
                                text: TextRef::src(i, shown_end),
                                link,
                                src: TextRef::NONE,
                            });
                            any_styled = true;
                            nodes.push(Node::Autolink(idx));
                            i = shown_end;
                            continue;
                        }
                    } else {
                        let mut url =
                            String::with_capacity(prefix.len().saturating_add(shown.len()));
                        url.push_str(prefix);
                        url.push_str(shown);
                        if let Some(safe) = sanitize_str(policy, &url) {
                            pending.flush(nodes, arena.len());
                            let link = push_arena(arena, safe);
                            let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                            extras.push(Extra {
                                text: TextRef::src(i, shown_end),
                                link,
                                src: TextRef::NONE,
                            });
                            any_styled = true;
                            nodes.push(Node::Autolink(idx));
                            i = shown_end;
                            continue;
                        }
                    }
                }
                pending.push_src(i, i.saturating_add(1), s, arena);
                i = i.saturating_add(1);
            }
            b'@' => {
                if let Some((local_bytes, domain_bytes)) =
                    email_autolink(s, i, pending.as_str(s, arena))
                {
                    let (addr_ref, link_ref) = match pending {
                        Pending::Slice(a, b) => {
                            let keep_end = b.saturating_sub(local_bytes);
                            let local = s.get(keep_end..b).unwrap_or_default();
                            let domain =
                                s.get(i..i.saturating_add(domain_bytes)).unwrap_or_default();
                            pending = Pending::Slice(a, keep_end);
                            pending.flush(nodes, arena.len());
                            let addr_ref = if b == i {
                                TextRef::src(keep_end, i.saturating_add(domain_bytes))
                            } else {
                                let st = arena.len();
                                arena.push_str(local);
                                arena.push_str(domain);
                                TextRef::arena(st, arena.len())
                            };
                            let lk_start = arena.len();
                            arena.push_str("mailto:");
                            arena.push_str(local);
                            arena.push_str(domain);
                            (addr_ref, TextRef::arena(lk_start, arena.len()))
                        }
                        Pending::Arena(start) => {
                            let cut = arena.len().saturating_sub(local_bytes);
                            let local = arena.get(cut..).unwrap_or_default().to_owned();
                            let domain =
                                s.get(i..i.saturating_add(domain_bytes)).unwrap_or_default();
                            arena.truncate(cut);
                            pending = Pending::Arena(start);
                            pending.flush(nodes, arena.len());
                            let addr_start = arena.len();
                            arena.push_str(&local);
                            arena.push_str(domain);
                            let addr_ref = TextRef::arena(addr_start, arena.len());
                            let lk_start = arena.len();
                            arena.push_str("mailto:");
                            arena.push_str(&local);
                            arena.push_str(domain);
                            (addr_ref, TextRef::arena(lk_start, arena.len()))
                        }
                        Pending::Empty => (TextRef::EMPTY, TextRef::NONE),
                    };
                    let idx = u32::try_from(extras.len()).unwrap_or(u32::MAX);
                    extras.push(Extra { text: addr_ref, link: link_ref, src: TextRef::NONE });
                    any_styled = true;
                    nodes.push(Node::Autolink(idx));
                    i = i.saturating_add(domain_bytes);
                    continue;
                }
                pending.push_src(i, i.saturating_add(1), s, arena);
                i = i.saturating_add(1);
            }
            _ => {
                pending.push_src(i, i.saturating_add(1), s, arena);
                i = i.saturating_add(1);
            }
        }
    }
    // Fast path: every special byte fell through as literal text (e.g., unmatched backticks).
    if nodes.is_empty() {
        let string = match pending {
            Pending::Empty => String::new(),
            Pending::Slice(a, b) => s.get(a..b).unwrap_or_default().to_owned(),
            Pending::Arena(start) => arena.get(start..).unwrap_or_default().to_owned(),
        };
        return trim_line_ends(Text { string, spans: Vec::new() }, has_newline);
    }
    pending.flush(nodes, arena.len());
    if has_closer && delim_stack.len() >= 2 && process_emphasis(delims, delim_stack, 0) {
        any_styled = true;
    }
    if !any_styled {
        return trim_line_ends(Text { string: s.to_owned(), spans: Vec::new() }, has_newline);
    }
    trim_line_ends(
        flatten(nodes, delims, extras, &mut scratch.links, s, arena, s.len(), all_ascii),
        has_newline,
    )
}

// MARK: Emphasis

fn process_emphasis(delims: &mut [Delim], stack: &[u32], bottom: usize) -> bool {
    // Openers bottom per (char in {*, _, ~}, closer can open, closer count % 3).
    let mut bottoms = [[[bottom; 3]; 2]; 3];
    let mut matched_any = false;
    let mut ci = bottom;
    while let Some(&c_idx) = stack.get(ci) {
        let Some(closer) = delims.get(c_idx as usize).copied() else {
            ci = ci.saturating_add(1);
            continue;
        };
        if !closer.can_close || closer.count == 0 {
            ci = ci.saturating_add(1);
            continue;
        }
        let ch_idx = match closer.ch {
            b'*' => 0usize,
            b'_' => 1usize,
            _ => 2usize,
        };
        let open_idx = usize::from(closer.can_open);
        let mod_idx = (closer.orig % 3) as usize;
        let floor = bottom.max(
            bottoms
                .get(ch_idx)
                .and_then(|a| a.get(open_idx))
                .and_then(|a| a.get(mod_idx))
                .copied()
                .unwrap_or(bottom),
        );
        let mut found = None;
        let mut oi = ci;
        while oi > floor {
            oi = oi.saturating_sub(1);
            let Some(&o_idx) = stack.get(oi) else { break };
            let Some(o) = delims.get(o_idx as usize) else { break };
            if o.ch == closer.ch && o.can_open && o.count > 0 {
                if closer.ch == b'~' {
                    if o.count == closer.count {
                        found = Some((oi, o_idx as usize, o.count));
                        break;
                    }
                } else {
                    let sum = o.orig.saturating_add(closer.orig);
                    let odd = (o.can_close || closer.can_open)
                        && sum % 3 == 0
                        && !(o.orig % 3 == 0 && closer.orig % 3 == 0);
                    if !odd {
                        found = Some((oi, o_idx as usize, o.count));
                        break;
                    }
                }
            }
        }
        let Some((found_si, found_di, opener_count)) = found else {
            if let Some(slot) = bottoms
                .get_mut(ch_idx)
                .and_then(|a| a.get_mut(open_idx))
                .and_then(|a| a.get_mut(mod_idx))
            {
                *slot = ci;
            }
            ci = ci.saturating_add(1);
            continue;
        };
        matched_any = true;
        let (used, is_em) = if closer.ch == b'~' {
            (closer.count, false)
        } else if opener_count >= 2 && closer.count >= 2 {
            (2, false)
        } else {
            (1, true)
        };
        if let Some(o) = delims.get_mut(found_di) {
            o.count = o.count.saturating_sub(used);
            if is_em {
                o.open_a = o.open_a.saturating_add(1);
            } else {
                o.open_b = o.open_b.saturating_add(1);
            }
            if o.count == 0 {
                o.can_open = false;
            }
        }
        let closer_done = if let Some(c) = delims.get_mut(c_idx as usize) {
            c.count = c.count.saturating_sub(used);
            if is_em {
                c.close_a = c.close_a.saturating_add(1);
            } else {
                c.close_b = c.close_b.saturating_add(1);
            }
            c.count == 0
        } else {
            true
        };
        // Delimiters between them are literal.
        for &mid_idx in stack.get(found_si.saturating_add(1)..ci).unwrap_or_default() {
            if let Some(d) = delims.get_mut(mid_idx as usize) {
                d.can_open = false;
                d.can_close = false;
            }
        }
        if closer_done {
            ci = ci.saturating_add(1);
        }
    }
    matched_any
}
