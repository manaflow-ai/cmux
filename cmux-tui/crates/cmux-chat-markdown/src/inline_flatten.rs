//! Flattening compact inline nodes into display text and merged UTF-16 style spans.

use crate::chars::{canon_eq_opt, utf16_len};
use crate::inline::{Delim, Extra, Node};
use crate::inline_fast::TextRef;
use crate::{Span, Text, style};

// MARK: Flatten

struct Flat<'a> {
    out: String,
    spans: Vec<Span>,
    len16: usize,
    run_start: usize,
    run_style: u16,
    run_link: Option<&'a str>,
    run_image: Option<&'a str>,
    all_ascii: bool,
}

impl<'a> Flat<'a> {
    #[inline(always)]
    fn cut(&mut self) {
        if self.len16 > self.run_start && self.run_style != 0 {
            self.spans.push(Span {
                location: self.run_start,
                length: self.len16.saturating_sub(self.run_start),
                style: self.run_style,
                link: self.run_link.map(str::to_owned),
                image: self.run_image.map(str::to_owned),
            });
        }
        self.run_start = self.len16;
    }

    #[inline(always)]
    fn set(&mut self, s: u16, l: Option<&'a str>, image: Option<&'a str>) {
        if s == self.run_style {
            if l.is_none() && self.run_link.is_none() && image.is_none() && self.run_image.is_none()
            {
                return;
            }
            if (l == self.run_link || canon_eq_opt(l, self.run_link))
                && (image == self.run_image || canon_eq_opt(image, self.run_image))
            {
                return;
            }
        }
        self.cut();
        self.run_style = s;
        self.run_link = l;
        self.run_image = image;
    }

    #[inline(always)]
    fn emit(&mut self, s: &str) {
        self.out.push_str(s);
        let add = if self.all_ascii { s.len() } else { utf16_len(s) };
        self.len16 = self.len16.saturating_add(add);
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn flatten(
    nodes: &[Node],
    delims: &[Delim],
    extras: &[Extra],
    links: &mut Vec<TextRef>,
    s: &str,
    arena: &str,
    cap: usize,
    all_ascii: bool,
) -> Text {
    let mut f = Flat {
        out: String::with_capacity(cap),
        spans: Vec::with_capacity(delims.len() / 2),
        len16: 0,
        run_start: 0,
        run_style: 0,
        run_link: None,
        run_image: None,
        all_ascii,
    };
    let mut style_now = 0u16;
    let mut em_count = 0u32;
    let mut strong_count = 0u32;
    let mut strike_count = 0u32;
    links.clear();
    for n in nodes {
        let link_now = links.last().map(|r| r.resolve(s, arena));
        match *n {
            Node::Text(r) => {
                f.set(style_now, link_now, None);
                f.emit(r.resolve(s, arena));
            }
            Node::Code(r) => {
                f.set(style_now | style::CODE, link_now, None);
                f.emit(r.resolve(s, arena));
            }
            Node::Autolink(idx) => {
                if let Some(ex) = extras.get(idx as usize) {
                    let l = ex.link.resolve_opt(s, arena).or(link_now);
                    f.set(style_now | style::LINK, l, None);
                    f.emit(ex.text.resolve(s, arena));
                }
            }
            Node::Image(idx) => {
                if let Some(ex) = extras.get(idx as usize) {
                    let l2 = ex.link.resolve_opt(s, arena).or(link_now);
                    let st = if l2.is_some() { style::IMAGE | style::LINK } else { style::IMAGE };
                    f.set(style_now | st, l2, Some(ex.src.resolve(s, arena)));
                    f.emit(ex.text.resolve(s, arena));
                }
            }
            Node::Delim(idx) => {
                let Some(d) = delims.get(idx as usize) else { continue };
                if d.close_a > 0 {
                    em_count = em_count.saturating_sub(d.close_a);
                    if em_count == 0 {
                        style_now &= !style::EMPHASIS;
                    }
                }
                if d.close_b > 0 {
                    if d.ch == b'~' {
                        strike_count = strike_count.saturating_sub(d.close_b);
                        if strike_count == 0 {
                            style_now &= !style::STRIKE;
                        }
                    } else {
                        strong_count = strong_count.saturating_sub(d.close_b);
                        if strong_count == 0 {
                            style_now &= !style::STRONG;
                        }
                    }
                }
                if d.count > 0 {
                    f.set(style_now, link_now, None);
                    let cnt = d.count as usize;
                    if cnt == 1 {
                        f.out.push(char::from(d.ch));
                    } else {
                        f.out.extend(std::iter::repeat_n(char::from(d.ch), cnt));
                    }
                    f.len16 = f.len16.saturating_add(cnt);
                }
                if d.open_a > 0 {
                    em_count = em_count.saturating_add(d.open_a);
                    style_now |= style::EMPHASIS;
                }
                if d.open_b > 0 {
                    if d.ch == b'~' {
                        strike_count = strike_count.saturating_add(d.open_b);
                        style_now |= style::STRIKE;
                    } else {
                        strong_count = strong_count.saturating_add(d.open_b);
                        style_now |= style::STRONG;
                    }
                }
            }
            Node::LinkOpen(d) => {
                links.push(d);
                style_now |= style::LINK;
            }
            Node::LinkClose => {
                links.pop();
                if links.is_empty() {
                    style_now &= !style::LINK;
                }
            }
            Node::Br => {
                f.set(style_now, link_now, None);
                f.out.push('\n');
                f.len16 = f.len16.saturating_add(1);
            }
        }
    }
    f.cut();
    Text { string: f.out, spans: merge(f.spans) }
}

fn merge(mut spans: Vec<Span>) -> Vec<Span> {
    if spans.len() <= 1 {
        return spans;
    }
    // dedup_by passes the later span first and keeps the earlier span on a match.
    // Extend that earlier span in place, preserving its metadata and allocation.
    spans.dedup_by(|x, l| {
        if l.location.saturating_add(l.length) == x.location
            && l.style == x.style
            && (l.link == x.link || canon_eq_opt(l.link.as_deref(), x.link.as_deref()))
            && (l.image == x.image || canon_eq_opt(l.image.as_deref(), x.image.as_deref()))
        {
            l.length = l.length.saturating_add(x.length);
            true
        } else {
            false
        }
    });
    spans
}

pub(crate) fn plain(
    ns: &[Node],
    delims: &[Delim],
    extras: &[Extra],
    s: &str,
    arena: &str,
) -> String {
    let mut out = String::new();
    for n in ns {
        match *n {
            Node::Text(t) | Node::Code(t) => out.push_str(t.resolve(s, arena)),
            Node::Autolink(idx) | Node::Image(idx) => {
                if let Some(ex) = extras.get(idx as usize) {
                    out.push_str(ex.text.resolve(s, arena));
                }
            }
            Node::Delim(idx) => {
                if let Some(d) = delims.get(idx as usize) {
                    out.extend(std::iter::repeat_n(char::from(d.ch), d.count as usize));
                }
            }
            Node::Br => out.push(' '),
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod merge_span_tests {
    use super::*;

    fn span(location: usize, length: usize, style: u16, link: Option<&str>) -> Span {
        Span { location, length, style, link: link.map(str::to_owned), image: None }
    }

    #[test]
    fn merge_reuses_the_owned_span_buffer() {
        let spans =
            vec![span(0, 1, style::LINK, Some("one")), span(1, 2, style::LINK, Some("one"))];
        let buffer = spans.as_ptr();
        let merged = merge(spans);
        assert_eq!(merged.as_ptr(), buffer);
        assert_eq!(merged, vec![span(0, 3, style::LINK, Some("one"))]);
    }

    #[test]
    fn merge_chains_keep_first_metadata_and_respect_boundaries() {
        let first = span(0, 1, style::LINK, Some("é"));
        let mut other_image = span(6, 1, style::LINK, Some("é"));
        other_image.image = Some("different".to_owned());
        let input = vec![
            first.clone(),
            span(1, 2, style::LINK, Some("e\u{301}")),
            span(3, 1, style::LINK, Some("é")),
            span(5, 1, style::LINK, Some("é")),
            other_image.clone(),
            span(7, 1, style::CODE, None),
            span(8, 1, style::LINK, Some("other")),
        ];
        assert_eq!(
            merge(input),
            vec![
                Span { length: 4, ..first },
                span(5, 1, style::LINK, Some("é")),
                other_image,
                span(7, 1, style::CODE, None),
                span(8, 1, style::LINK, Some("other")),
            ]
        );
        assert!(merge(Vec::new()).is_empty());
        let single = span(0, 1, style::CODE, None);
        assert_eq!(merge(vec![single.clone()]), vec![single]);
    }
}
