//! What `cmux dev stress-mock` makes, decided without I/O: each mock workspace's name, key and
//! group, the prompt each new turn gets, and which idle chat gets the next one. Seeded, so a run is
//! repeatable.

use cmux_mock_codex::content::{PROMPTS, TITLES};
use cmux_mock_codex::rng::Rng;
use serde::{Deserialize, Serialize};

/// The harness profile id the mock runs as: Codex's own, so nothing above acpmux can tell it from
/// Codex (the build's `harnesses/codex.toml` takes the place of the found Codex until `clear`).
pub(super) const PROFILE: &str = "codex";

/// Every name acpmux gives the person's Codex (`config/discover.rs`): `codex`, and `codex-app-server`
/// and `codex-acp` beside it. The mock takes them all: a model list or a chat under another of them
/// ran the real Codex (2026-12-04 04:42Z, the DEV daemon's live model list as `codex-app-server` and
/// `codex-acp`).
pub(super) const CODEX_NAMES: [&str; 3] = [PROFILE, "codex-app-server", "codex-acp"];

/// The sidebar groups mock workspaces go in, in order. Every `UNGROUPED_EVERY`th workspace goes in
/// none, so the phone's list has grouped and loose rows.
const GROUPS: [&str; 12] = [
    "Stress Alpha",
    "Stress Bravo",
    "Stress Charlie",
    "Stress Delta",
    "Stress Echo",
    "Stress Foxtrot",
    "Stress Golf",
    "Stress Hotel",
    "Stress India",
    "Stress Juliet",
    "Stress Kilo",
    "Stress Lima",
];
const UNGROUPED_EVERY: usize = 10;
pub(super) const MAX_GROUPS: usize = GROUPS.len();

/// One mock workspace and its chat.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Seat {
    pub index: usize,
    /// The workspace key: a lowercase UUID made from the run's seed and the index, so a retried
    /// seed reuses the same workspace.
    pub key: String,
    pub name: String,
    pub group: Option<String>,
    /// The acpmux session, once made.
    #[serde(default)]
    pub session: Option<String>,
}

/// `count` workspaces over `groups` groups.
pub(super) fn seats(count: usize, groups: usize, seed: u64) -> Vec<Seat> {
    let groups = groups.clamp(1, MAX_GROUPS);
    (0..count)
        .map(|index| {
            let title = TITLES.get(index % TITLES.len()).copied().unwrap_or_default();
            let group = (index % UNGROUPED_EVERY != UNGROUPED_EVERY - 1)
                .then(|| GROUPS.get(index % groups).copied().unwrap_or_default().to_owned());
            Seat {
                index,
                key: key(seed, index),
                name: format!("{title} #{index:03}"),
                group,
                session: None,
            }
        })
        .collect()
}

/// What one of the other workspaces shows: the mix a person has beside their agent chats.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub(super) enum Shows {
    /// A terminal running a program that keeps drawing.
    Terminal { argv: Vec<String> },
    /// A browser tab on a public page (no sign-in).
    Browser { url: String },
}

/// One workspace that is not a mock chat: a busy terminal or a live page.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Extra {
    pub index: usize,
    pub name: String,
    pub group: Option<String>,
    pub shows: Shows,
    /// The workspace's stable key, once made.
    #[serde(default)]
    pub key: Option<String>,
}

/// Programs that keep a terminal drawing: a ticking `top`, live system counters and a build log.
const TERMINALS: [(&str, &[&str]); 4] = [
    ("top", &["top", "-o", "cpu", "-s", "2"]),
    ("vm_stat", &["vm_stat", "2"]),
    ("iostat", &["iostat", "-w", "2"]),
    (
        "Build log",
        &[
            "/bin/sh",
            "-c",
            "i=0; while :; do i=$((i+1)); printf '%s worker %d: step %05d ok in %d ms\\n' \"$(date +%T)\" $$ $i $((i * 37 % 900 + 40)); sleep 1; done",
        ],
    ),
];

/// Public pages that need no sign-in; several change while open. Pages on a host docs/privacy.md does not list
/// use a reserved name (RFC 6761 `.test`), so the stress mock adds no new outbound host.
const PAGES: [(&str, &str); 8] = [
    ("Hacker News", "https://news.ycombinator.com/"),
    ("Time", "https://time.test/"),
    ("Wikipedia", "https://en.wikipedia.org/wiki/Special:Random"),
    ("GitHub Trending", "https://github.com/trending"),
    ("SwiftUI docs", "https://developer.apple.com/documentation/swiftui"),
    ("Rust std", "https://rust-std.test/std/"),
    ("MDN", "https://developer.mozilla.org/en-US/"),
    ("News", "https://news.test/"),
];

/// `terminals` busy terminals then `browsers` live pages, over the same `groups` as the chats
/// (every `UNGROUPED_EVERY`th in none).
pub(super) fn extras(terminals: usize, browsers: usize, groups: usize) -> Vec<Extra> {
    let groups = groups.clamp(1, MAX_GROUPS);
    let terminal = (0..terminals).map(|i| {
        let (name, argv) = TERMINALS.get(i % TERMINALS.len()).copied().unwrap_or_default();
        (name, Shows::Terminal { argv: argv.iter().map(|w| (*w).to_owned()).collect() })
    });
    let browser = (0..browsers).map(|i| {
        let (name, url) = PAGES.get(i % PAGES.len()).copied().unwrap_or_default();
        (name, Shows::Browser { url: url.to_owned() })
    });
    terminal
        .chain(browser)
        .enumerate()
        .map(|(index, (name, shows))| Extra {
            index,
            name: format!("{name} #{index:02}"),
            group: (index % UNGROUPED_EVERY != UNGROUPED_EVERY - 1)
                .then(|| GROUPS.get((index + 3) % groups).copied().unwrap_or_default().to_owned()),
            shows,
            key: None,
        })
        .collect()
}

/// A lowercase UUID (version 4 layout) from the seed and the index.
pub(super) fn key(seed: u64, index: usize) -> String {
    let mut rng = Rng::from_text(&format!("stress-mock:{seed}:{index}"));
    let (a, b) = (rng.next_u64(), rng.next_u64());
    let hex = format!("{a:016x}{b:016x}");
    let v = |r: std::ops::Range<usize>| hex.get(r).unwrap_or("0000");
    let variant = ["8", "9", "a", "b"].get((b >> 60) as usize % 4).copied().unwrap_or("8");
    format!("{}-{}-4{}-{variant}{}-{}", v(0..8), v(8..12), v(13..16), v(17..20), v(20..32))
}

/// The next turn's prompt: an ordinary request, as a person types it. The mock's own mix gives the
/// approvals, failures, long answers and plans; nothing in the prompt marks it.
pub(super) fn prompt(rng: &mut Rng) -> String {
    (*rng.pick(&PROMPTS)).to_owned()
}

/// Picks the next idle seat out of `busy` (true: its turn runs), uniformly; None when every seat is
/// busy.
pub(super) fn pick_idle(rng: &mut Rng, busy: &[bool]) -> Option<usize> {
    let idle = busy.iter().filter(|b| !**b).count();
    if idle == 0 {
        return None;
    }
    let nth = rng.range(0, idle as u64 - 1) as usize;
    busy.iter().enumerate().filter(|(_, b)| !**b).nth(nth).map(|(i, _)| i)
}

/// Which of `sessions` the state file still lists (`listed`): a chat `clear` ended, or one a new
/// seed replaced, is no longer driven.
pub(super) fn still_listed(sessions: &[String], listed: &[String]) -> Vec<bool> {
    sessions.iter().map(|s| listed.contains(s)).collect()
}

/// The seats a turn may start on: idle and still listed.
pub(super) fn closed_or_busy(busy: &[bool], listed: &[bool]) -> Vec<bool> {
    busy.iter().zip(listed).map(|(b, l)| *b || !*l).collect()
}

/// How long to wait before the next turn starts for `rate` turns a second, jittered by up to half
/// either way so starts do not tick.
pub(super) fn gap_ms(rng: &mut Rng, rate: f64) -> u64 {
    let base = (1000.0 / rate.max(0.01)) as u64;
    rng.range(base / 2, base + base / 2).max(1)
}

#[cfg(test)]
#[path = "plan_tests.rs"]
mod tests;
