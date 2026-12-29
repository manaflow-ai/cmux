//! The staged-update pre-warm record of the cmux macOS app: the rules of
//! the app's `StagedUpdatePrewarm` marker, in Rust, asked over the app FFI
//! (`include/cmux_update_prewarm.h`, linked through cmux-app-ffi). No I/O:
//! the app reads and writes the file.
//!
//! Why it exists (measured on a fleet Mac, 2026-11-16): a new copy of the
//! app, which each nightly update is, pays about 2 s in syspolicyd on the
//! first exec of its main executable. Running that executable once at the
//! staging path (`--cmux-prewarm-launch`, which exits at the top of main)
//! pays it ahead, and Sparkle's rename into place keeps it (a copy would
//! not). The pre-warm then runs `bin/cmux`, `cmux-tui --version` and each
//! Chromium Helper's `--version`, 5-7 s in all.
//!
//! The marker (`~/Library/Application Support/<bundle id>/launch-prewarm`)
//! used to hold only `<build>\n`, written after the whole sequence. A
//! Restart click seconds after staging cut the sequence before it, so a warm
//! launch read as cold, and a cold launch never said why. So each step now
//! writes one line, `<build> <state>[ <reason>]\n`: `started` before the
//! first exec, `main` once the main executable ran (the 2 s that matter),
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

/// The marker line for `build` in `state`, or none for a build that would
/// not read back (empty, or with whitespace). A skip reason is kept on one
/// line: control characters (newlines among them) become spaces, the ends
/// are trimmed and it is cut at [`MAX_REASON`] characters.
pub fn encode_marker(build: &str, state: &MarkerState) -> Option<String> {
    if build.is_empty() || build.chars().any(char::is_whitespace) {
        return None;
    }
    let word = state.word();
    let trimmed_reason = match state {
        MarkerState::Skipped(reason) => {
            reason.trim_matches(|c: char| c.is_control() || c.is_whitespace())
        }
        _ => "",
    };
    let reason_cap = if trimmed_reason.is_empty() {
        0
    } else {
        1usize.saturating_add(trimmed_reason.len().min(MAX_REASON.saturating_mul(4)))
    };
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
    if !trimmed_reason.is_empty() {
        line.push(' ');
        let mut trimmed_end = line.len();
        for ch in trimmed_reason.chars().take(MAX_REASON) {
            let mapped = if ch.is_control() { ' ' } else { ch };
            line.push(mapped);
            if !mapped.is_whitespace() {
                trimmed_end = line.len();
            }
        }
        line.truncate(trimmed_end);
    }
    line.push('\n');
    Some(line)
}

enum MarkerStateRef<'a> {
    Started,
    Main,
    Full,
    Skipped(&'a str),
}

struct MarkerRef<'a> {
    build: &'a str,
    state: MarkerStateRef<'a>,
    legacy: bool,
}

fn parse_marker_ref(text: &str) -> Option<MarkerRef<'_>> {
    let line = text.lines().next()?.trim();
    if line.is_empty() {
        return None;
    }
    let Some((build, rest)) = line.split_once(char::is_whitespace) else {
        return Some(MarkerRef { build: line, state: MarkerStateRef::Full, legacy: true });
    };
    let rest = rest.trim_start();
    let (word, reason) = rest.split_once(' ').unwrap_or((rest, ""));
    let state = match (word, reason) {
        ("started", "") => MarkerStateRef::Started,
        ("main", "") => MarkerStateRef::Main,
        ("full", "") => MarkerStateRef::Full,
        ("skipped", reason) => MarkerStateRef::Skipped(reason.trim()),
        _ => return None,
    };
    Some(MarkerRef { build, state, legacy: false })
}

/// The record in a marker file's text: the line form, or the legacy
/// `<build>\n` (a full run). None for an empty file or an unknown state, so
/// a marker from a newer app reads as no record rather than a wrong one.
pub fn parse_marker(text: &str) -> Option<Marker> {
    let parsed = parse_marker_ref(text)?;
    let state = match parsed.state {
        MarkerStateRef::Started => MarkerState::Started,
        MarkerStateRef::Main => MarkerState::Main,
        MarkerStateRef::Full => MarkerState::Full,
        MarkerStateRef::Skipped(reason) => MarkerState::Skipped(reason.to_owned()),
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

/// The verdict of `build`'s launch on the marker file's text (none when
/// there is no file). Another build's marker stays: it is a staged update
/// not installed yet.
pub fn launch_verdict(build: &str, marker_text: Option<&str>) -> Verdict {
    let verdict = |pre_warmed, reason: String, consume| Verdict { pre_warmed, reason, consume };
    if build.is_empty() {
        return verdict(false, "no_build".to_owned(), false);
    }
    let Some(marker) = marker_text.and_then(parse_marker_ref) else {
        return verdict(false, "no_record".to_owned(), false);
    };
    if marker.build != build {
        let mut reason =
            String::with_capacity("other_build:".len().saturating_add(marker.build.len()));
        reason.push_str("other_build:");
        reason.push_str(marker.build);
        return verdict(false, reason, false);
    }
    match marker.state {
        MarkerStateRef::Started => verdict(false, "started_not_finished".to_owned(), true),
        MarkerStateRef::Main => verdict(true, "main".to_owned(), true),
        MarkerStateRef::Full if marker.legacy => verdict(true, "full_legacy".to_owned(), true),
        MarkerStateRef::Full => verdict(true, "full".to_owned(), true),
        MarkerStateRef::Skipped(skip_reason) => {
            let mut reason =
                String::with_capacity("skipped:".len().saturating_add(skip_reason.len()));
            reason.push_str("skipped:");
            reason.push_str(skip_reason);
            verdict(false, reason, true)
        }
    }
}
