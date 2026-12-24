//! Turns a message into its template: values (times, ids, paths, URLs, numbers, quoted strings)
//! become placeholders so occurrences that differ only in values fold into one entry. The rules
//! of the Swift `ErrorNormalizer`.

use crate::text::{trim_whitespaces, utf8_prefix};
use regex::{Regex, RegexBuilder};
use std::borrow::Cow;
use std::sync::OnceLock;

const RULES: [(&str, &str); 12] = [
    (r"\x1b\[[0-9;]*[A-Za-z]", ""),
    (r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?", "<time>"),
    (r"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", "<uuid>"),
    (r"(?i)\b0x[0-9a-f]+\b", "<hex>"),
    (r#"[a-z]+://[^\s"'<>)]+"#, "<url>"),
    (
        r#"(?:~|/(?:Users|private|tmp|var|Applications|Library|opt|System|Volumes))(?:/[^\s"':,()\[\]]+)+"#,
        "<path>",
    ),
    (r#""[^"\n]{0,200}""#, "\"<str>\""),
    (r"'[^'\n]{0,200}'", "'<str>'"),
    (r"\b[A-Za-z]+_[0-9a-f]{6,}\b", "<id>"),
    (r"\b[0-9a-f]*\d[0-9a-f]*[a-f][0-9a-f]*\b|\b[0-9a-f]*[a-f][0-9a-f]*\d[0-9a-f]*\b", "<id>"),
    (r"\d+(?:\.\d+)?", "<n>"),
    (r"\s+", " "),
];

fn rules() -> &'static [(Regex, &'static str)] {
    static RULES_COMPILED: OnceLock<Vec<(Regex, &'static str)>> = OnceLock::new();
    RULES_COMPILED.get_or_init(|| {
        RULES
            .iter()
            .filter_map(|(pattern, replacement)| {
                RegexBuilder::new(pattern)
                    .size_limit(64 << 20)
                    .build()
                    .ok()
                    .map(|regex| (regex, *replacement))
            })
            .collect()
    })
}

#[inline]
fn apply_no_expand<'a>(current: Cow<'a, str>, rule: &Regex, replacement: &str) -> Cow<'a, str> {
    match current {
        Cow::Borrowed(s) => rule.replace_all(s, regex::NoExpand(replacement)),
        Cow::Owned(s) => match rule.replace_all(&s, regex::NoExpand(replacement)) {
            Cow::Borrowed(_) => Cow::Owned(s),
            Cow::Owned(replaced) => Cow::Owned(replaced),
        },
    }
}

#[inline]
fn needs_whitespace_collapse(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut prev_space = false;
    for &b in bytes {
        if b == b' ' {
            if prev_space {
                return true;
            }
            prev_space = true;
        } else if b.is_ascii_whitespace() || b >= 0x80 {
            return true;
        } else {
            prev_space = false;
        }
    }
    false
}

/// `message` with its values replaced by placeholders, trimmed and cut to `max_bytes` UTF-8 bytes.
pub fn template(message: &str, max_bytes: usize) -> String {
    let mut current = Cow::Borrowed(message);
    for (index, (rule, replacement)) in rules().iter().enumerate() {
        let should_run = {
            let s = current.as_ref();
            let b = s.as_bytes();
            match index {
                0 => b.contains(&0x1b),
                1 => b.len() >= 19 && b.contains(&b'-') && b.contains(&b':'),
                2 => b.len() >= 36 && b.contains(&b'-'),
                3 => b.windows(2).any(|w| w[0] == b'0' && (w[1] == b'x' || w[1] == b'X')),
                4 => s.contains("://"),
                5 => b.contains(&b'/'),
                6 => b.contains(&b'"'),
                7 => b.contains(&b'\''),
                8 => b.contains(&b'_'),
                9 => {
                    b.iter().any(|byte| byte.is_ascii_digit())
                        && b.iter().any(|byte| matches!(byte, b'a'..=b'f'))
                }
                10 => b.iter().any(|byte| byte.is_ascii_digit() || *byte >= 0x80),
                11 => needs_whitespace_collapse(s),
                _ => true,
            }
        };
        if should_run {
            current = apply_no_expand(current, rule, replacement);
        }
    }
    utf8_prefix(trim_whitespaces(current.as_ref()), max_bytes)
}
