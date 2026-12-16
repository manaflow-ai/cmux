//! The parser as it was before #84256 (linear inline emphasis/backtick scans, mark stacks,
//! borrowed block lines, ASCII fast paths in `chars`), kept verbatim as the differential
//! oracle: `differential_tests.rs` and the cargo-fuzz target in `fuzz/` assert the crate's
//! [`crate::parse`], [`crate::parse_tail`] and [`crate::parse_inline`] return exactly what
//! these return, on any text. Built only for tests and the `reference` feature (the fuzz crate).
#![allow(dead_code, clippy::all)]

mod block;
mod chars;
mod inline;

use crate::{Block, Document, LinkPolicy, Refs, Text};

/// The pre-#84256 `sanitize` (it calls this module's `chars::is_edge`).
pub(crate) fn sanitize(policy: &dyn LinkPolicy, raw: &str) -> Option<String> {
    let t = raw.trim_matches(chars::is_edge);
    if t.is_empty() || !chars::has_scheme(t) {
        return None;
    }
    policy.allows(t).then(|| t.to_owned())
}

/// The pre-#84256 [`crate::parse`].
pub fn parse(text: &str, policy: &dyn LinkPolicy) -> Document {
    let lines = block::split_lines(text);
    let mut refs = Refs::default();
    let mut blocks = block::parse(&lines, &mut refs, None, true, 0, policy);
    if !refs.is_empty() {
        let mut again = Refs::default();
        blocks = block::parse(&lines, &mut again, Some(&refs), true, 0, policy);
    }
    let is_rich = blocks.iter().any(|b| b.rich);
    Document { blocks, is_rich }
}

/// The pre-#84256 [`crate::parse_tail`].
pub fn parse_tail(text: &str, from: usize, policy: &dyn LinkPolicy) -> Vec<Block> {
    let tail = block::split_lines(block::line_suffix(text, from));
    let mut refs = Refs::default();
    let mut blocks = block::parse(&tail, &mut refs, None, true, 0, policy);
    for b in &mut blocks {
        b.lines = (b.lines.0.saturating_add(from), b.lines.1.saturating_add(from));
    }
    blocks
}

/// The pre-#84256 [`crate::parse_inline`].
pub fn parse_inline(text: &str, breaks: bool, policy: &dyn LinkPolicy) -> Text {
    inline::parse(text, breaks, None, policy)
}

/// A policy that allows every URL, so the differential also walks the link paths the default
/// policy refuses.
#[derive(Clone, Copy, Debug, Default)]
pub struct AllowAll;

impl LinkPolicy for AllowAll {
    fn allows(&self, _url: &str) -> bool {
        true
    }

    fn image_placeholder(&self, alt: &str) -> String {
        format!("<{alt}>")
    }
}

/// Asserts the crate's parser returns what the pre-#84256 parser returns on `text`: the whole
/// document, a streamed tail from a few lines, and the inline parser with and without breaks,
/// under the default policy and an allow-everything one. The proptest, the `parse_differential`
/// fuzz target and the regression replay all call this.
pub fn assert_same(text: &str) {
    let policies: [&dyn LinkPolicy; 2] = [&crate::DefaultPolicy, &AllowAll];
    for policy in policies {
        assert_eq!(crate::parse(text, policy), parse(text, policy), "parse on {text:?}");
        for breaks in [true, false] {
            assert_eq!(
                crate::parse_inline(text, breaks, policy),
                parse_inline(text, breaks, policy),
                "parse_inline(breaks: {breaks}) on {text:?}"
            );
        }
        let lines = text.matches('\n').count();
        for from in [1, lines / 2, lines] {
            assert_eq!(
                crate::parse_tail(text, from, policy),
                parse_tail(text, from, policy),
                "parse_tail(from: {from}) on {text:?}"
            );
        }
    }
}
