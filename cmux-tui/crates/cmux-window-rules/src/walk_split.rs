//! Make cmux Yours as variant slots: every contested screen of the intro walk
//! is a slot with named arms, each install gets one bundle (an arm per slot)
//! assigned once at the front door, and each walk's end is recorded against
//! that bundle, so a contested step can run as a split instead of a single
//! daily pick (Leo, ask-b9fd9d4f9c: "i think we can hill climb user-facing
//! decisions").
//!
//! The assignment is a pure function of the install key: the same install
//! always gets the same bundle (FNV-1a 64 over a per-slot salt, never std's
//! randomized hasher), so a relaunch or a replay of the walk never reshuffles
//! it. Every slot ships with its split off: everyone gets today's arm until a
//! slot's `split_permille` is raised. The app sends the install key
//! (`onboarding_walk_bundle`) and logs each walk's outcome as the record built
//! here (`onboarding_walk_outcome`); `tally` folds those records into the
//! per-bundle counts a split is judged on.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// One contested screen and its arms. `arms[0]` is the arm that ships today.
#[derive(Clone, Copy, Debug)]
pub struct Slot {
    pub id: &'static str,
    pub arms: &'static [&'static str],
    /// Share of installs (per mille) shown `arms[1]` instead of `arms[0]`.
    /// 0 is off; 500 is a 50/50 split.
    pub split_permille: u16,
}

/// The walk's contested screens, with the arms the gallery draws for each
/// (webviews `MakeItYoursStep` looks and `walkArms.tsx`). All splits are off.
pub const SLOTS: &[Slot] = &[
    Slot {
        id: "screen",
        arms: &["preview", "segmented", "form", "cards", "rows"],
        split_permille: 0,
    },
    Slot { id: "look", arms: &["grid", "hero", "list"], split_permille: 0 },
    Slot { id: "trust", arms: &["rows", "cards"], split_permille: 0 },
    Slot { id: "tune", arms: &["three", "five", "twoTone"], split_permille: 0 },
    Slot { id: "exit", arms: &["chat", "summary", "tryIt"], split_permille: 0 },
    Slot { id: "footer", arms: &["today", "undoRedo"], split_permille: 0 },
];

/// Bumped when the slot table changes meaning, so old and new bundles never
/// count together.
pub const VERSION: u32 = 1;

/// One install's bundle: the arm it sees on each slot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bundle {
    /// `wb1-` then each slot's arm index, in slot order (`wb1-000000` is today's walk).
    pub id: String,
    pub arms: BTreeMap<String, String>,
}

fn fnv1a(parts: &[&[u8]]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for part in parts {
        for byte in part.iter().chain(std::iter::once(&0u8)) {
            hash ^= u64::from(*byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
    }
    hash
}

/// The arm index `slot` shows the install with `install_key`.
fn arm_index(slot: &Slot, install_key: &str) -> usize {
    if slot.split_permille == 0 || slot.arms.len() < 2 {
        return 0;
    }
    let bucket =
        fnv1a(&[b"cmux-walk", &VERSION.to_le_bytes(), slot.id.as_bytes(), install_key.as_bytes()])
            % 1000;
    usize::from(bucket < u64::from(slot.split_permille))
}

fn bundle_for(slots: &[Slot], install_key: &str) -> Bundle {
    let indices: Vec<usize> = slots.iter().map(|slot| arm_index(slot, install_key)).collect();
    let id = format!("wb{VERSION}-{}", indices.iter().map(|i| i.to_string()).collect::<String>());
    let arms = slots
        .iter()
        .zip(&indices)
        .map(|(slot, &i)| {
            let arm = slot.arms.get(i).or_else(|| slot.arms.first()).copied().unwrap_or_default();
            (slot.id.to_string(), arm.to_string())
        })
        .collect();
    Bundle { id, arms }
}

/// The bundle for one install.
pub fn bundle(install_key: &str) -> Bundle {
    bundle_for(SLOTS, install_key)
}

/// How a walk ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Ending {
    Started,
    Completed,
    Skipped,
}

/// The record the app logs at a walk's start and end.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    pub version: u32,
    pub bundle: String,
    pub ending: Ending,
    /// The screen the walk was on (its index in the walk) when it ended.
    pub screen: u32,
}

pub fn outcome(bundle: &str, ending: Ending, screen: u32) -> Outcome {
    Outcome { version: VERSION, bundle: bundle.to_string(), ending, screen }
}

/// Per-bundle counts: started, completed, skipped.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Tally {
    pub started: u64,
    pub completed: u64,
    pub skipped: u64,
}

/// Folds outcome records into per-bundle counts, current version only.
pub fn tally(records: &[Outcome]) -> BTreeMap<String, Tally> {
    let mut counts: BTreeMap<String, Tally> = BTreeMap::new();
    for record in records.iter().filter(|record| record.version == VERSION) {
        let entry = counts.entry(record.bundle.clone()).or_default();
        match record.ending {
            Ending::Started => entry.started += 1,
            Ending::Completed => entry.completed += 1,
            Ending::Skipped => entry.skipped += 1,
        }
    }
    counts
}

/// The arm each slot shows for `bundle` (`wb1-` then one arm index per slot),
/// or `None` for another version's id, a wrong length or an index past a
/// slot's arms. The inverse of the id `bundle` writes.
pub fn arms_of(bundle: &str) -> Option<BTreeMap<String, String>> {
    arms_of_in(SLOTS, bundle)
}

fn arms_of_in(slots: &[Slot], bundle: &str) -> Option<BTreeMap<String, String>> {
    let digits = bundle.strip_prefix(&format!("wb{VERSION}-"))?;
    if digits.len() != slots.len() {
        return None;
    }
    slots
        .iter()
        .zip(digits.chars())
        .map(|(slot, digit)| {
            let arm = slot.arms.get(digit.to_digit(10)? as usize)?;
            Some((slot.id.to_string(), arm.to_string()))
        })
        .collect()
}

/// What a split is read on, per arm: every slot, every arm it showed, the
/// started, completed and skipped counts of the walks that saw that arm (a
/// walk counts once under each slot), and where skipped walks stopped (walk
/// screen index to count), which names the contested step. Records of another
/// version or an id that does not decode are counted in `unread`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArmReadback {
    pub by_arm: BTreeMap<String, BTreeMap<String, Tally>>,
    pub skipped_at_screen: BTreeMap<u32, u64>,
    pub records: u64,
    pub unread: u64,
}

pub fn readback(records: &[Outcome]) -> ArmReadback {
    readback_in(SLOTS, records)
}

fn readback_in(slots: &[Slot], records: &[Outcome]) -> ArmReadback {
    let mut out = ArmReadback::default();
    for record in records {
        out.records += 1;
        let arms = if record.version == VERSION { arms_of_in(slots, &record.bundle) } else { None };
        let Some(arms) = arms else {
            out.unread += 1;
            continue;
        };
        for (slot, arm) in arms {
            let entry = out.by_arm.entry(slot).or_default().entry(arm).or_default();
            match record.ending {
                Ending::Started => entry.started += 1,
                Ending::Completed => entry.completed += 1,
                Ending::Skipped => entry.skipped += 1,
            }
        }
        if record.ending == Ending::Skipped {
            *out.skipped_at_screen.entry(record.screen).or_default() += 1;
        }
    }
    out
}

/// The records in an `outcomes.jsonl` (one JSON record per line, as the app
/// appends them); a blank or unreadable line (a torn last append) is dropped.
pub fn parse_records(jsonl: &str) -> Vec<Outcome> {
    jsonl
        .lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str(line).ok())
        .collect()
}

#[cfg(test)]
#[path = "walk_split_tests.rs"]
mod tests;
