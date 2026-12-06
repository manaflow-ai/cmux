//! A Chief thought's headline: its last bold heading line ("**Checking the tests**", how Claude and
//! Codex title their reasoning summaries), else its last sentence, as plain text of at most
//! [`LIMIT`] characters (grapheme clusters, what Swift counts). `None` for a thought with no words.
//!
//! The live book publishes this, not the whole thought, so a streamed thought token changes the
//! store's live state only when the line a person sees changes.

use unicode_segmentation::UnicodeSegmentation;

/// Most characters a headline keeps.
pub const LIMIT: usize = 72;

/// Foundation's `CharacterSet.whitespaces`: tab and the space separators (Unicode Zs).
fn is_space(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{00A0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

fn trim_spaces(s: &str) -> &str {
    s.trim_matches(is_space)
}

/// Swift's `isNewline` for a line break (`split(whereSeparator: \.isNewline)`).
fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\u{000B}' | '\u{000C}' | '\r' | '\u{0085}' | '\u{2028}' | '\u{2029}')
}

/// The headline of `thought`, or `None` when it has no words.
pub fn headline(thought: &str) -> Option<String> {
    // A line of only rule marks (`*****`, `---`, `* * *`) has no words: it neither heads the
    // thought nor ends it, so a heading above it still names the thought.
    let lines: Vec<&str> = thought
        .split(is_newline)
        .filter(|line| !line.is_empty())
        .map(trim_spaces)
        .filter(|line| line.chars().any(|c| !"*-_".contains(c) && !c.is_whitespace()))
        .collect();
    // The last `**heading**` line with something between its marks, else the last sentence.
    let heading = lines.iter().rev().find_map(|line| {
        let g: Vec<&str> = line.graphemes(true).collect();
        match g.as_slice() {
            ["*", "*", mid @ .., "*", "*"] if !mid.is_empty() => Some(mid.concat()),
            _ => None,
        }
    });
    let raw = match heading {
        Some(heading) => heading,
        None => last_sentence(lines.last()?),
    };
    let plain = raw.replace("**", "").replace('`', "");
    let plain = plain.trim_matches(|c: char| "*_#> ".contains(c) || is_space(c));
    if plain.is_empty() {
        return None;
    }
    let g: Vec<&str> = plain.graphemes(true).collect();
    if g.len() <= LIMIT {
        return Some(plain.to_owned());
    }
    let kept: String = g.iter().take(LIMIT.saturating_sub(1)).copied().collect();
    Some(format!("{}…", trim_spaces(&kept)))
}

/// The last sentence of `line` (after its last ". ", then "! ", then "? "), or the line.
fn last_sentence(line: &str) -> String {
    let trimmed = trim_spaces(line);
    // The last grapheme only: a "." carrying a combining mark is not a sentence end.
    let body = match trimmed.graphemes(true).next_back() {
        Some("." | "!" | "?") => trimmed.strip_suffix(['.', '!', '?']).unwrap_or(trimmed),
        _ => trimmed,
    };
    let mut rest = body;
    for end in [". ", "! ", "? "] {
        if let Some((_, after)) = rest.rsplit_once(end) {
            rest = after;
        }
    }
    let sentence = trim_spaces(rest);
    if sentence.is_empty() { trimmed } else { sentence }.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_of_rule_marks_is_not_a_heading() {
        for rule in ["*****", "******", "** **", "*** ***", "---", "* * *"] {
            let thought = format!("**Checking the tests**\n\nThe suite is slow.\n\n{rule}");
            assert_eq!(headline(&thought).as_deref(), Some("Checking the tests"), "{rule}");
        }
        assert_eq!(headline("*****"), None);
        assert_eq!(headline("Reading the logs.\n\n*****").as_deref(), Some("Reading the logs"));
    }

    #[test]
    fn the_last_heading_wins_and_keeps_inner_marks() {
        assert_eq!(
            headline("**First**\n\nbody\n\n**Second step**").as_deref(),
            Some("Second step")
        );
        assert_eq!(headline("**Fix *the* bug**").as_deref(), Some("Fix *the* bug"));
    }

    #[test]
    fn a_long_headline_ends_in_an_ellipsis_at_the_limit() {
        let long = "word ".repeat(30);
        let got = headline(&long).unwrap();
        assert_eq!(got.graphemes(true).count(), LIMIT);
        assert!(got.ends_with("word…") || got.ends_with("wor…") || got.ends_with('…'));
    }
}
