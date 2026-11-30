//! `!` on the new tab screen (the Mac app's `NewTabTypeAhead.delta`): what to
//! type so a prompt showing what was sent shows what is typed now. Pure.

use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// DEL (the shell's backspace) for each character of `sent` after the common
/// prefix, then the rest of `typed`. Characters are grapheme clusters, and
/// two are equal when canonically equivalent, as Swift's `Character`s are.
pub fn delta(sent: &str, typed: &str) -> String {
    let sent: Vec<&str> = sent.graphemes(true).collect();
    let typed: Vec<&str> = typed.graphemes(true).collect();
    let common = sent.iter().zip(&typed).take_while(|(a, b)| same(a, b)).count();
    let mut out = "\u{7f}".repeat(sent.len() - common);
    out.extend(typed.iter().skip(common).copied());
    out
}

fn same(a: &str, b: &str) -> bool {
    a == b || a.nfd().eq(b.nfd())
}

#[cfg(test)]
#[path = "tabs_type_ahead_tests.rs"]
mod tests;
