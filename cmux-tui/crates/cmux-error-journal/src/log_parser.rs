//! Turns daemon log text (tracing lines, Rust panics) into events: WARN/WARNING lines are
//! warnings, ERROR lines errors, FATAL/CRITICAL lines and panics faults. The rules of the Swift
//! `LogLineParser`.

use crate::entry::{Event, Level};
use crate::text::{parse_iso8601, split_lines, trim_whitespaces};
use regex::Regex;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::OnceLock;

struct Patterns {
    ansi: Regex,
    level: Regex,
    panic: Regex,
    timestamp: Regex,
}

fn patterns() -> Option<&'static Patterns> {
    static PATTERNS: OnceLock<Option<Patterns>> = OnceLock::new();
    PATTERNS
        .get_or_init(|| {
            Some(Patterns {
                ansi: Regex::new(r"\x1b\[[0-9;]*[A-Za-z]").ok()?,
                level: Regex::new(r"\b(WARN|WARNING|ERROR|FATAL|CRITICAL)\b").ok()?,
                // ICU's `(.*)$`: `.` stops at a line terminator and `$` also matches before a final one.
                panic: Regex::new(
                    r"panicked at ([^\s:]+:\d+)(?::\d+)?:?\s*([^\n\x0B\x0C\r\u{85}\u{2028}\u{2029}]*)(?:\r\n|[\n\x0B\x0C\r\u{85}\u{2028}\u{2029}])?$",
                )
                .ok()?,
                timestamp: Regex::new(r"^\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)").ok()?,
            })
        })
        .as_ref()
}

fn line_date(patterns: &Patterns, line: &str) -> Option<f64> {
    parse_iso8601(patterns.timestamp.captures(line)?.get(1)?.as_str())
}

#[inline]
fn strip_ansi<'a>(patterns: &Patterns, raw: &'a str) -> Cow<'a, str> {
    if raw.as_bytes().contains(&0x1b) {
        patterns.ansi.replace_all(raw, "")
    } else {
        Cow::Borrowed(raw)
    }
}

#[inline]
fn may_have_level_word(line: &str) -> bool {
    let bytes = line.as_bytes();
    if bytes.len() < 4 {
        return false;
    }
    bytes.windows(4).any(|w| matches!(w, b"WARN" | b"ERRO" | b"FATA" | b"CRIT"))
}

/// The events in `text` from `source`'s log `file`; a line with no leading timestamp is dated `now`.
pub fn log_events(text: &str, source: &str, file: &str, now: f64) -> Vec<Event> {
    let Some(patterns) = patterns() else { return Vec::new() };
    let raw_lines = split_lines(text, false);
    let mut context: Option<BTreeMap<String, String>> = None;
    let mut events = Vec::new();
    let mut index = 0;
    while let Some(&raw_line) = raw_lines.get(index) {
        index += 1;
        let line = strip_ansi(patterns, raw_line);
        let line_str = line.as_ref();
        if line_str.contains("panicked at ")
            && let Some(captures) = patterns.panic.captures(line_str)
            && let (Some(frame), Some(rest)) = (captures.get(1), captures.get(2))
        {
            let date = line_date(patterns, line_str).unwrap_or(now);
            let mut message = trim_whitespaces(rest.as_str()).to_owned();
            if message.is_empty()
                && let Some(&raw_next) = raw_lines.get(index)
            {
                let next = strip_ansi(patterns, raw_next);
                message = trim_whitespaces(next.as_ref()).to_owned();
                index += 1;
            }
            let ctx = context
                .get_or_insert_with(|| BTreeMap::from([("file".to_owned(), file.to_owned())]))
                .clone();
            events.push(Event {
                source: source.to_owned(),
                level: Level::Fault,
                message: format!("panic: {message}"),
                top_frame: Some(frame.as_str().to_owned()),
                context: ctx,
                date,
            });
            continue;
        }
        if !may_have_level_word(line_str) {
            continue;
        }
        let Some(word) = patterns.level.find(line_str) else {
            continue;
        };
        let date = line_date(patterns, line_str).unwrap_or(now);
        let level = match word.as_str() {
            "WARN" | "WARNING" => Level::Warning,
            "ERROR" => Level::Error,
            _ => Level::Fault,
        };
        let message = line_str
            .get(word.end()..)
            .unwrap_or_default()
            .trim_matches(|c| matches!(c, ' ' | ':' | ']' | '-' | '\t'));
        let ctx = context
            .get_or_insert_with(|| BTreeMap::from([("file".to_owned(), file.to_owned())]))
            .clone();
        events.push(Event {
            source: source.to_owned(),
            level,
            message: if message.is_empty() { line.into_owned() } else { message.to_owned() },
            top_frame: None,
            context: ctx,
            date,
        });
    }
    events
}
