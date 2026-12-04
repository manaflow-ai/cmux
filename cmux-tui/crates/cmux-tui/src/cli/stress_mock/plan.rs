//! What `cmux dev stress-mock` makes, decided without I/O: each mock workspace's name, key and
//! group, the prompt each new turn gets, and which idle chat gets the next one. Seeded, so a run is
//! repeatable.

use cmux_mock_codex::content::{PROMPTS, TITLES};
use cmux_mock_codex::rng::Rng;
use serde::{Deserialize, Serialize};

/// The harness profile id the mock runs as: Codex's own, so nothing above acpmux can tell it from
/// Codex (the build's `harnesses/codex.toml` takes the place of the found Codex until `clear`).
pub(super) const PROFILE: &str = "codex";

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
            let title = TITLES[index % TITLES.len()];
            let group = (index % UNGROUPED_EVERY != UNGROUPED_EVERY - 1)
                .then(|| GROUPS[index % groups].to_owned());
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

/// A lowercase UUID (version 4 layout) from the seed and the index.
pub(super) fn key(seed: u64, index: usize) -> String {
    let mut rng = Rng::from_text(&format!("stress-mock:{seed}:{index}"));
    let (a, b) = (rng.next_u64(), rng.next_u64());
    let hex = format!("{a:016x}{b:016x}");
    let v = |r: std::ops::Range<usize>| hex.get(r).unwrap_or("0000");
    let variant = ["8", "9", "a", "b"][(b >> 60) as usize % 4];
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

/// How long to wait before the next turn starts for `rate` turns a second, jittered by up to half
/// either way so starts do not tick.
pub(super) fn gap_ms(rng: &mut Rng, rate: f64) -> u64 {
    let base = (1000.0 / rate.max(0.01)) as u64;
    rng.range(base / 2, base + base / 2).max(1)
}

#[cfg(test)]
#[path = "plan_tests.rs"]
mod tests;
