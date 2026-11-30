//! Part of `Hub` (a child of `transfer_history.rs`). What a daemon has checked of a chat's pack
//! outlives the daemon: the trust in a chat's sealed segments (`pack_checked`: they hold the log's
//! lines at its stamp) is also kept in the pack store, as `checked.json`, so the first seal or
//! pack of a chat after a restart extends the pack from its sealed end, as every later one does,
//! instead of checking every sealed segment against the whole log again.
//!
//! Before, each daemon's first seal of a chat rendered and hashed its whole log (an 8.6 GB chat:
//! 7.2 million records through `display_logged` and `serde_json`, minutes of one core), and a
//! daemon relaunched every half hour paid it every life. Earlier builds wrote those lines to a
//! `work-*` folder first and left 3.5 to 8.4 GB there whenever a relaunch cut the pack short.
//!
//! The kept trust holds only while everything it was made from holds: the log's stamp
//! ([`Store::log_stamp`], persisted in the chat's `STAMP`; a rewrite of lines already written
//! bumps it), this daemon's build ([`crate::build_info::build`]: another build may write other
//! lines for the same records, and an unstamped build is never trusted), and the sealed
//! segments it covered, by a hash of their hashes, still the first segments of the manifest. A
//! segment sealed after it was extended from it at the same stamp. Any failed seal, a purged or
//! moved chat, and a history that arrived (`unpack_staged`) forget it, on disk too.
//!
//! A kept trust also holds in a daemon of another build when both write a chat's lines by the
//! same rules ([`PACK_LINE_RULES`], pinned by `pack_line_rules_tests.rs`): a NIGHTLY that
//! changed nothing of them does not render and hash every packed chat's whole log again at its
//! first seal or compaction. Before, every install did, on two threads at a whole core each
//! (cosmic-gray, 2026-11-30: `acpmux-pack-grow` and `acpmux-compaction-outline`, 2,316 of 2,316
//! samples each). The kept trust also names every segment of the pack, the open tail too
//! (`all_hash`): a pack asked through the seq the pack already ends at, at the same stamp, finds
//! nothing to do ([`Hub::pack_current`]).
//!
//! The seal scratch folders in the pack store are named for their owner pid
//! (`work-<pid>-<uuid>`), and one whose owner is gone, or one named before that and older than
//! this daemon, is removed at the next seal of the chat and at hub start
//! (`transfer_out.rs` `dead_scratch`).

use super::*;
use serde::{Deserialize, Serialize};

/// The version of the rules a chat's lines are written by for its pack (`transfer_history.rs`
/// `emit_lines`: the line format, `display_logged`): a kept trust of the same rules holds in any
/// build. A change to those lines bumps it (`pack_line_rules_tests.rs` fails until it does).
pub(in crate::hub) const PACK_LINE_RULES: u32 = 1;

/// The kept trust's file in a chat's pack store.
const TRUST_FILE: &str = "checked.json";

/// What `checked.json` holds.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeptTrust {
    /// The log's stamp the segments were checked at.
    stamp: u64,
    /// The build that checked them.
    build: String,
    /// How many of the manifest's first segments, all sealed, were checked.
    sealed: usize,
    /// SHA-256 of their `raw_hash`es, one a line.
    sealed_hash: String,
    /// The [`PACK_LINE_RULES`] of the build that checked them (none from a build before it).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rules: Option<u32>,
    /// The same hash of every segment of the pack, the open tail too, as it was trusted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    all_hash: Option<String>,
}

/// The hash [`sealed_hash`] makes of every segment of `manifest`, sealed or not.
fn all_hash(manifest: &pack::Manifest) -> String {
    let mut joined = String::with_capacity(manifest.segments.len() * 65);
    for segment in &manifest.segments {
        joined.push_str(&segment.raw_hash);
        joined.push('\n');
    }
    crate::sha256::sha256_hex(joined.as_bytes())
}

fn read_kept(store: &pack::Store) -> Option<KeptTrust> {
    let bytes = std::fs::read(store.root().join(TRUST_FILE)).ok()?;
    serde_json::from_slice::<KeptTrust>(&bytes).ok()
}

/// The hash of the manifest's first `n` segments, when there are that many and all are sealed.
fn sealed_hash(manifest: &pack::Manifest, n: usize) -> Option<String> {
    let first = manifest.segments.get(..n).filter(|s| !s.is_empty())?;
    if !first.iter().all(|s| s.sealed) {
        return None;
    }
    let mut joined = String::with_capacity(n * 65);
    for segment in first {
        joined.push_str(&segment.raw_hash);
        joined.push('\n');
    }
    Some(crate::sha256::sha256_hex(joined.as_bytes()))
}

/// Whether this build may keep trust across daemons: an unstamped build's lines are not known
/// to be any other unstamped build's.
fn build_kept() -> Option<&'static str> {
    Some(crate::build_info::build()).filter(|b| *b != "unstamped")
}

impl Hub {
    /// Whether chat `id`'s sealed segments in `store` are trusted at the log's stamp `stamp`:
    /// checked by this daemon, or by an earlier one of this build whose trust still holds
    /// (module docs), which this daemon then holds too.
    pub(in crate::hub) fn pack_trusted(&self, id: &str, store: &pack::Store, stamp: u64) -> bool {
        if self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).get(id) == Some(&stamp) {
            return true;
        }
        let Some(kept) = read_kept(store) else { return false };
        let same_lines = build_kept() == Some(kept.build.as_str())
            || (super::pack_reuse() && kept.rules == Some(PACK_LINE_RULES));
        if kept.stamp != stamp || !same_lines {
            return false;
        }
        let Ok(Some(manifest)) = pack::Manifest::load(store, id) else { return false };
        if sealed_hash(&manifest, kept.sealed).as_deref() != Some(kept.sealed_hash.as_str()) {
            return false;
        }
        self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned(), stamp);
        true
    }

    /// Records that every sealed segment of `manifest`, chat `id`'s pack in `store`, holds the
    /// log's lines at stamp `stamp`: for this daemon, and in the store for the next one.
    pub(in crate::hub) fn trust_pack(
        &self,
        id: &str,
        store: &pack::Store,
        stamp: u64,
        manifest: &pack::Manifest,
    ) {
        self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned(), stamp);
        let path = store.root().join(TRUST_FILE);
        let sealed = manifest.segments.iter().take_while(|s| s.sealed).count();
        // Kept by the rules its lines are written by; an unstamped build's only with them.
        let build = build_kept().or(super::pack_reuse().then(crate::build_info::build));
        let kept = build.zip(sealed_hash(manifest, sealed)).map(|(build, sealed_hash)| {
            KeptTrust {
                stamp,
                build: build.to_owned(),
                sealed,
                sealed_hash,
                rules: Some(PACK_LINE_RULES),
                all_hash: Some(all_hash(manifest)),
            }
        });
        let written = match kept {
            Some(kept) => serde_json::to_vec(&kept)
                .map_err(std::io::Error::other)
                .and_then(|bytes| crate::home_fs::write(&path, bytes)),
            None => crate::home_fs::remove_file(&path).or_else(not_found_is_ok),
        };
        if let Err(error) = written {
            // The next daemon checks the segments again; nothing is trusted wrongly.
            tracing::debug!(session = %id, "chat pack trust not kept: {error}");
        }
    }

    /// Whether chat `id`'s pack `manifest` in `store`, trusted at the log's stamp, already ends at
    /// seq `through` and is, every segment of it, the pack a trusted pack made: packing through
    /// `through` again would make the same pack. The caller has checked the trust
    /// ([`Self::pack_trusted`]) and holds the chat's `PackTurn`.
    pub(in crate::hub) fn pack_current(
        &self,
        id: &str,
        store: &pack::Store,
        manifest: &pack::Manifest,
        through: u64,
    ) -> bool {
        if !super::pack_reuse() {
            return false;
        }
        let ends =
            manifest.segments.last().and_then(|s| s.seq).is_some_and(|(_, hi)| hi == through);
        if !ends {
            return false;
        }
        let trusted_at = self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).get(id).copied();
        let Some(kept) = read_kept(store) else { return false };
        // The kept file is the one the trust at this stamp wrote, of this very pack.
        Some(kept.stamp) == trusted_at
            && kept.all_hash.is_some_and(|h| h == all_hash(manifest))
    }

    /// Forgets the trust in chat `id`'s sealed segments, this daemon's and the kept one.
    pub(in crate::hub) fn forget_pack_trust(&self, id: &str) {
        self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // The path only (`session_path`): `session_dir` of a fork writes its whole history into
        // it first, and a pack file is no record of the chat's.
        if let Some(chat) = self.store.session_path(id) {
            let _ = crate::home_fs::remove_file(chat.join(PACK_DIR).join(TRUST_FILE));
        }
    }

    /// [`sweep_pack_work_in`] of every chat this daemon holds, at its start: the evicted ones
    /// too, whose folders keep their pack stores (and whatever scratch a gone daemon left there).
    /// The path only: a start's sweep of every chat through `session_dir` copied each fork's
    /// whole history into the fork (`long_chat_tests`, a fork's Session Info copies none).
    pub(in crate::hub) fn sweep_all_pack_work(&self) {
        let mut ids: Vec<String> =
            self.sessions.lock().unwrap_or_else(|e| e.into_inner()).keys().cloned().collect();
        ids.extend(self.evicted.rows().iter().map(|row| row.keys.id.clone()));
        for id in ids {
            if let Some(chat) = self.store.session_path(&id) {
                sweep_pack_work_in(&chat.join(PACK_DIR));
            }
        }
    }
}

/// A new seal scratch folder in the pack store at `root`, named for this process.
pub(in crate::hub) fn pack_work_dir(root: &Path) -> PathBuf {
    root.join(format!("work-{}-{}", std::process::id(), uuid::Uuid::now_v7().simple()))
}

/// Removes the seal scratch a gone daemon left in the pack store folder `dir` (module docs).
pub(in crate::hub) fn sweep_pack_work_in(dir: &Path) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let changed = entry.metadata().and_then(|m| m.modified()).ok();
        if name.starts_with("work-") && super::transfer_out::dead_scratch(&name, changed) {
            tracing::info!(
                "removing {name} in {}: seal scratch of a daemon that is gone",
                dir.display()
            );
            let _ = crate::home_fs::remove_dir_all(entry.path());
        }
    }
}

fn not_found_is_ok(error: std::io::Error) -> std::io::Result<()> {
    match error.kind() {
        std::io::ErrorKind::NotFound => Ok(()),
        _ => Err(error),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "pack_trust_tests.rs"]
mod tests;
