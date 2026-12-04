//! Part of `lane_reports.rs`. The lane links outlive the daemon: each link (lane, parent, asked)
//! is written to `lane-links.json` in the acpmux home when it is made or ended, and read back
//! once the store is loaded, so a lane started before a daemon restart still reports to its
//! starter after it.
//!
//! Before this, the links were kept in memory only and made only by `session/new`. A restart
//! left every lane with its `lane.reportsTo` tag and no link, so none of its turns reported
//! again: not its replies, not a failed turn, not a stranded one (`lane_stranded`). On one lane
//! host on 2026-11-29 the daemon restarted at 11:38:33 and 15:25:08; two lanes' turns failed 5 s
//! and 3 s later (their model route refused) and their starter heard nothing, for 2 h and 25 min,
//! until it looked. One of the two had sent 19 reports before the first restart that morning
//! and none of the 8 turns it ended after it.
//!
//! The tag still never makes a link (`lane_detach.rs`): a link is read back only from this file,
//! which the hub alone writes, and only while the lane's tag still names that parent, both
//! sessions are here and open, and the link makes no loop. A detach, a removed or changed tag,
//! or a close in between ends it, as it would have with the daemon up. A link read back has no
//! report history: its next turn's report goes, even one the same as its last.

use super::*;
use std::path::{Path, PathBuf};

/// The file in the acpmux home.
pub(crate) const FILE: &str = "lane-links.json";

/// One link as the file keeps it.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Saved {
    pub lane: String,
    pub parent: String,
    #[serde(default)]
    pub asked: bool,
}

#[derive(Debug, Default, serde::Serialize, serde::Deserialize)]
struct SavedFile {
    #[serde(default)]
    links: Vec<Saved>,
}

/// The links of `links`, as the file keeps them, in lane order.
pub(super) fn saved(links: &BTreeMap<String, Link>) -> Vec<Saved> {
    links
        .iter()
        .map(|(lane, l)| Saved { lane: lane.clone(), parent: l.parent.clone(), asked: l.asked })
        .collect()
}

/// The links a file holds; none for a missing or unreadable one.
pub(super) fn read(path: &Path) -> Vec<Saved> {
    let Ok(bytes) = std::fs::read(path) else { return Vec::new() };
    match serde_json::from_slice::<SavedFile>(&bytes) {
        Ok(f) => f.links,
        Err(e) => {
            tracing::warn!(path = %path.display(), "lane links not read back: {e}");
            Vec::new()
        }
    }
}

impl Hub {
    /// Opens the watches and the lane links the daemon keeps in its `home`.
    pub(crate) fn watches_and_lane_links_open(&self, home: &Path) {
        self.watches.open(&home.join("watches.json"));
        self.lane_links_open(home.join(FILE));
    }

    /// From now on the links are kept in `path` (the daemon's home; tests their own folder).
    pub(crate) fn lane_links_open(&self, path: PathBuf) {
        let _ = self.lane_reports.file.set(path);
    }

    /// Writes the links as they are now, if they are kept in a file.
    pub(crate) fn lane_links_save(&self) {
        let Some(path) = self.lane_reports.file.get() else { return };
        let file = SavedFile { links: self.lane_links(|links| saved(links)) };
        match serde_json::to_vec(&file) {
            Ok(bytes) => crate::config::write_atomic_later(path, bytes),
            Err(e) => tracing::warn!("lane links not written: {e}"),
        }
    }

    /// Reads the kept links back once the store is loaded (module docs): how many came back.
    pub(crate) fn lane_links_restore(&self) -> usize {
        let Some(path) = self.lane_reports.file.get() else { return 0 };
        let mut back = 0;
        for s in read(path) {
            if self.lane_relink(&s) {
                back += 1;
            }
        }
        if back > 0 {
            tracing::info!(
                links = back,
                "lane links read back: these lanes report to their starters again"
            );
        }
        // What did not come back is dropped from the file.
        self.lane_links_save();
        back
    }

    /// Makes link `s` again if it still holds: the lane's tag names the parent, both are here
    /// and open, no link is there already and it makes no loop.
    fn lane_relink(&self, s: &Saved) -> bool {
        if s.lane == s.parent || self.lane_below(&s.parent, &s.lane) {
            return false;
        }
        let Some(lane) = self.session_get(&s.lane).filter(|l| l.id == s.lane) else {
            return false;
        };
        let tagged = lane.read_meta(|m| m.tags.get(TAG).map(|t| t.value.clone()));
        if tagged.as_deref() != Some(s.parent.as_str()) {
            return false;
        }
        self.lane_links(|links| {
            if links.contains_key(&s.lane) || !self.lane_open(&s.parent) || !self.lane_open(&s.lane)
            {
                return false;
            }
            let link = Link { parent: s.parent.clone(), asked: s.asked, ..Link::default() };
            links.insert(s.lane.clone(), link);
            true
        })
    }
}
