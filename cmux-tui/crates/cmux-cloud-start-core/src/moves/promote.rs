//! Promote the Cloud copy when its source never returns (RFD 0206, option 3; Leo, via the
//! coordinator: "Publish option 3 and build the next step"): the one rule both the `cmux link`
//! CLI and the app (op `cloud_move_promote_row`, `cloud_move_promote_target`) read, so the
//! folder row's line, its action and the CLI's refusals never disagree.
//!
//! Pure: the caller reads the seed record, the machine's partial note and the disk, and hands
//! the facts here.
//!
//! - A folder is a [`candidate`] only when the machine says it is partial because its source went
//!   away (`sync_barrier::partial`, reason [`SOURCE_MISSING`]) and this Mac's seed record points at
//!   a local path that no longer exists. Either fact alone is not enough: a partial note with the
//!   source present means a resume is due, and a missing path with a whole copy can already come
//!   back with Bring Back Local.
//! - Promotion happens only on the person's action (the row's Keep Cloud Copy), never on its own.
//! - A promoted folder comes back only into a new folder ([`target`]), which carries
//!   [`PARTIAL_FILE`] so it never reads as whole.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The partial note's reason when the source folder went away mid-copy.
pub const SOURCE_MISSING: &str = "source_missing";
/// The file at a brought-back folder's root that says it is partial. Local; never pushed.
pub const PARTIAL_FILE: &str = ".cmux-partial";
/// The words added to a brought-back folder's name when its old path is taken.
pub const FROM_CLOUD: &str = "(from Cloud)";

/// What the caller read about one folder.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    /// This Mac has a seed record for (folder, machine folder).
    #[serde(default)]
    pub record: bool,
    /// The record's local path exists.
    #[serde(default)]
    pub local_exists: bool,
    /// The machine's partial note's reason, or None when the copy is whole.
    #[serde(default)]
    pub partial_reason: Option<String>,
    /// The record carries `promoted`.
    #[serde(default)]
    pub promoted: bool,
    /// The record's local path holds [`PARTIAL_FILE`] (a folder brought back from a promoted copy).
    #[serde(default)]
    pub partial_file: bool,
    /// How many files the machine's copy lacks, when known.
    #[serde(default)]
    pub missing: Option<u64>,
}

/// Whether a folder may be promoted, and if not, why.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Candidate {
    /// Both facts hold: the Cloud copy is the only one.
    Yes,
    /// The machine's copy is whole: Bring Back Local works.
    Whole,
    /// The copy is partial for a reason other than [`SOURCE_MISSING`].
    OtherReason,
    /// This Mac has no seed record, so it cannot confirm the source is gone.
    NoRecord,
    /// The source is still here: a resume is due, not a promotion.
    SourcePresent,
}

/// The candidate rule (module docs).
pub fn candidate(record: bool, local_exists: bool, partial_reason: Option<&str>) -> Candidate {
    match partial_reason {
        None => Candidate::Whole,
        Some(reason) if reason != SOURCE_MISSING => Candidate::OtherReason,
        Some(_) if !record => Candidate::NoRecord,
        Some(_) if local_exists => Candidate::SourcePresent,
        Some(_) => Candidate::Yes,
    }
}

/// The folder row's state: its line and its one action are the app's words for each.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Row {
    /// Nothing to say: the row reads as a normal folder.
    None,
    /// "Folder deleted on this Mac. The Cloud copy is the only one." Action: Keep Cloud Copy.
    Candidate,
    /// "Cloud copy is the source (partial, N files missing)". Action: Bring Back to New Folder.
    Promoted { missing: Option<u64> },
    /// "A folder is back at PATH. The Cloud copy is still the source." Actions: Resume From This
    /// Mac, Keep Apart.
    PromotedSourceBack,
    /// Brought back into a new folder: no line; the folder carries [`PARTIAL_FILE`].
    Rehydrated,
}

/// The row state for `facts`.
pub fn row(facts: &Facts) -> Row {
    if facts.promoted {
        return match (facts.local_exists, facts.partial_file) {
            (true, true) => Row::Rehydrated,
            (true, false) => Row::PromotedSourceBack,
            (false, _) => Row::Promoted { missing: facts.missing },
        };
    }
    match candidate(facts.record, facts.local_exists, facts.partial_reason.as_deref()) {
        Candidate::Yes => Row::Candidate,
        _ => Row::None,
    }
}

/// The row's line, in the words every surface shows (`cmux link seed promote --status` today);
/// None for a row that reads as a normal folder. `local` is the record's path.
pub fn line(row: Row, local: &Path) -> Option<String> {
    match row {
        Row::None | Row::Rehydrated => None,
        Row::Candidate => {
            Some("Folder deleted on this Mac. The Cloud copy is the only one.".to_owned())
        }
        Row::Promoted { missing: Some(1) } => {
            Some("Cloud copy is the source (partial, 1 file missing)".to_owned())
        }
        Row::Promoted { missing: Some(n) } => {
            Some(format!("Cloud copy is the source (partial, {n} files missing)"))
        }
        Row::Promoted { missing: None } => Some("Cloud copy is the source (partial)".to_owned()),
        Row::PromotedSourceBack => Some(format!(
            "A folder is back at {}. The Cloud copy is still the source.",
            local.display()
        )),
    }
}

/// One of a row's actions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    /// Promote: the Cloud copy becomes the source.
    KeepCloudCopy,
    /// `seed fetch --adopt` into [`target`].
    BringBackToNewFolder,
    /// `promote --undo`: the folder back at the old path resumes into the Cloud copy.
    ResumeFromThisMac,
    /// Push the folder back at the old path to a new machine folder instead.
    KeepApart,
}

impl Action {
    /// The action's name, as the row shows it.
    pub fn title(self) -> &'static str {
        match self {
            Action::KeepCloudCopy => "Keep Cloud Copy",
            Action::BringBackToNewFolder => "Bring Back to New Folder",
            Action::ResumeFromThisMac => "Resume From This Mac",
            Action::KeepApart => "Keep Apart",
        }
    }
}

/// The row's actions, the one it leads with first.
pub fn actions(row: Row) -> &'static [Action] {
    match row {
        Row::None | Row::Rehydrated => &[],
        Row::Candidate => &[Action::KeepCloudCopy],
        Row::Promoted { .. } => &[Action::BringBackToNewFolder],
        Row::PromotedSourceBack => &[Action::ResumeFromThisMac, Action::KeepApart],
    }
}

/// Where a promoted folder comes back: `old` while nothing is there, else `<name> (from Cloud)`
/// beside it, then `<name> (from Cloud) 2`, 3, ... until `exists` says the name is free.
pub fn target(old: &Path, exists: impl Fn(&Path) -> bool) -> PathBuf {
    if !exists(old) {
        return old.to_path_buf();
    }
    let name = old.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let parent = old.parent().unwrap_or_else(|| Path::new(""));
    let base =
        if name.is_empty() { FROM_CLOUD.to_string() } else { format!("{name} {FROM_CLOUD}") };
    let first = parent.join(&base);
    if !exists(&first) {
        return first;
    }
    let mut n = 2u64;
    loop {
        let path = parent.join(format!("{base} {n}"));
        if !exists(&path) {
            return path;
        }
        n = n.saturating_add(1);
    }
}

#[cfg(test)]
#[path = "promote_tests.rs"]
mod tests;
