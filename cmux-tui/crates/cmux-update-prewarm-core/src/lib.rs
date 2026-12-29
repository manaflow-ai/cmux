//! The macOS app's staged-update pre-warm record: the marker line each step
//! writes and what a build's first launch reads from it.
//!
//! No I/O, no paths, no clock. The app writes one line per staged build to
//! `prewarmed-build.txt`: `started` before the first exec, `main` after the
//! main executable ran (the launch-blocking syspolicyd cost is paid),
//! `full` at the end, or `skipped <reason>` when it does not run. The
//! build's first launch reads it with [`launch_verdict`].
//!
//! [`ops::call`] is the one JSON entry point.

pub mod ffi;
pub mod ops;

use serde::Serialize;

/// The longest skip reason a marker keeps, in characters.
pub const MAX_REASON: usize = 200;

/// How far a staged build's pre-warm got.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MarkerState {
    /// Written before the first exec; still there means it was cut.
    Started,
    /// The main executable ran: syspolicyd's first-exec cost is paid.
    Main,
    /// Every step ran.
    Full,
    /// The pre-warm did not run, and why.
    Skipped(String),
}

impl MarkerState {
    fn word(&self) -> &'static str {
        match self {
            Self::Started => "started",
            Self::Main => "main",
            Self::Full => "full",
            Self::Skipped(_) => "skipped",
        }
    }
}

/// One marker file's record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Marker {
    pub build: String,
    pub state: MarkerState,
    /// The old `<build>\n` form, written only after the whole sequence.
    pub legacy: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ParsedState<'a> {
    Started,
    Main,
    Full,
    Skipped(&'a str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ParsedMarker<'a> {
    build: &'a str,
    state: ParsedState<'a>,
    legacy: bool,
}

/// Encodes a marker line from borrowed components without allocating intermediate strings.
pub(crate) fn encode_marker_parts(
    build: &str,
    word: &str,
    skipped_reason: Option<&str>,
) -> Option<String> {
    if build.is_empty() || build.chars().any(char::is_whitespace) {
        return None;
    }
    let reason_cap =
        skipped_reason.map_or(0, |r| r.len().min(MAX_REASON.saturating_mul(4)).saturating_add(1));
    let mut line = String::with_capacity(
        build
            .len()
            .saturating_add(1)
            .saturating_add(word.len())
            .saturating_add(reason_cap)
            .saturating_add(1),
    );
    line.push_str(build);
    line.push(' ');
    line.push_str(word);
    if let Some(reason) = skipped_reason {
        push_one_line_reason(&mut line, reason);
    }
    line.push('\n');
    Some(line)
}

/// The marker line for `build` in `state`, or none for a build that would
/// not read back (empty, or with whitespace). A skip reason is kept on one
/// line: control characters (newlines among them) become spaces, the ends
/// are trimmed and it is cut at [`MAX_REASON`] characters.
pub fn encode_marker(build: &str, state: &MarkerState) -> Option<String> {
    let skipped = match state {
        MarkerState::Skipped(reason) => Some(reason.as_str()),
        MarkerState::Started | MarkerState::Main | MarkerState::Full => None,
    };
    encode_marker_parts(build, state.word(), skipped)
}

fn push_one_line_reason(out: &mut String, reason: &str) {
    let mut chars = reason.chars().map(|c| if c.is_control() { ' ' } else { c });
    let Some(first) = chars.find(|c| !c.is_whitespace()) else {
        return;
    };
    out.push(' ');
    out.push(first);
    let mut last_non_ws_len = out.len();
    for ch in chars.take(MAX_REASON.saturating_sub(1)) {
        out.push(ch);
        if !ch.is_whitespace() {
            last_non_ws_len = out.len();
        }
    }
    out.truncate(last_non_ws_len);
}

fn parse_marker_borrowed(text: &str) -> Option<ParsedMarker<'_>> {
    let line = text.lines().next()?.trim();
    if line.is_empty() {
        return None;
    }
    let Some((build, rest)) = line.split_once(char::is_whitespace) else {
        return Some(ParsedMarker { build: line, state: ParsedState::Full, legacy: true });
    };
    let rest = rest.trim_start();
    let (word, reason) = rest.split_once(' ').unwrap_or((rest, ""));
    let state = match (word, reason) {
        ("started", "") => ParsedState::Started,
        ("main", "") => ParsedState::Main,
        ("full", "") => ParsedState::Full,
        ("skipped", reason) => ParsedState::Skipped(reason.trim()),
        _ => return None,
    };
    Some(ParsedMarker { build, state, legacy: false })
}

/// The record in a marker file's text: the line form, or the legacy
/// `<build>\n` (a full run). None for an empty file or an unknown state, so
/// a marker from a newer app reads as no record rather than a wrong one.
pub fn parse_marker(text: &str) -> Option<Marker> {
    let parsed = parse_marker_borrowed(text)?;
    let state = match parsed.state {
        ParsedState::Started => MarkerState::Started,
        ParsedState::Main => MarkerState::Main,
        ParsedState::Full => MarkerState::Full,
        ParsedState::Skipped(reason) => MarkerState::Skipped(reason.to_owned()),
    };
    Some(Marker { build: parsed.build.to_owned(), state, legacy: parsed.legacy })
}

/// What a launch of `build` records about its pre-warm.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Verdict {
    /// The main executable ran ahead, so this launch skipped syspolicyd's 2 s.
    pub pre_warmed: bool,
    /// Why, for launch-times.jsonl: `no_build`, `no_record`, `other_build:<b>`,
    /// `started_not_finished`, `main`, `full`, `full_legacy` or `skipped:<reason>`.
    pub reason: String,
    /// Delete the marker: it was this build's and is now spent.
    pub consume: bool,
}

fn prefixed(prefix: &str, tail: &str) -> String {
    let mut out = String::with_capacity(prefix.len().saturating_add(tail.len()));
    out.push_str(prefix);
    out.push_str(tail);
    out
}

/// The verdict of `build`'s launch on the marker file's text (none when
/// there is no file). Another build's marker stays: it is a staged update
/// not installed yet.
pub fn launch_verdict(build: &str, marker_text: Option<&str>) -> Verdict {
    let verdict = |pre_warmed, reason: &str, consume| Verdict {
        pre_warmed,
        reason: reason.to_owned(),
        consume,
    };
    if build.is_empty() {
        return verdict(false, "no_build", false);
    }
    let Some(marker) = marker_text.and_then(parse_marker_borrowed) else {
        return verdict(false, "no_record", false);
    };
    if marker.build != build {
        return Verdict {
            pre_warmed: false,
            reason: prefixed("other_build:", marker.build),
            consume: false,
        };
    }
    match marker.state {
        ParsedState::Started => verdict(false, "started_not_finished", true),
        ParsedState::Main => verdict(true, "main", true),
        ParsedState::Full if marker.legacy => verdict(true, "full_legacy", true),
        ParsedState::Full => verdict(true, "full", true),
        ParsedState::Skipped(reason) => {
            Verdict { pre_warmed: false, reason: prefixed("skipped:", reason), consume: true }
        }
    }
}
