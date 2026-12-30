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
//! bumps it), the lines version ([`LINES`]: the shape of the lines a pack is made of), and the
//! sealed segments it covered, by a hash of their hashes, still the first segments of the
//! manifest. A segment sealed after it was extended from it at the same stamp. Any failed seal,
//! a purged or moved chat, and a history that arrived (`unpack_staged`) forget it, on disk too.
//! The pack's own format (its params, its turn rule) is checked by `pack_after` and `pack_kept`,
//! which pack whole when either differs.
//!
//! Not the daemon's build. It was: a trust held only for the build that checked it. Leo's
//! NIGHTLY updates several times a day, and each update's daemon found every growing chat's
//! trust another build's, packed it whole and checked every sealed segment against the log
//! again. On his Mac on 2026-12-16, after a take-over by a new NIGHTLY, the daemon spent 12 of
//! its first 16 minutes of CPU on it (`acpmux-pack-grow` busy in every sample), one chat at a
//! time across 1.1 to 1.6 GB chats of 1,700 to 2,000 sealed segments. What a build changes in
//! the lines is the display line acpmux stamps on a permission ask (`display_logged`), and a
//! reader works that out again whenever it reads the record, whatever the line kept; a sealed
//! segment made by an earlier build is a good pack of the log. A change to the lines a reader
//! does not redo bumps [`LINES`], and every kept trust goes with it.
//!
//! The seal scratch folders in the pack store are named for their owner pid
//! (`work-<pid>-<uuid>`), and one whose owner is gone, or one named before that and older than
//! this daemon, is removed at the next seal of the chat and at hub start
//! (`transfer_out.rs` `dead_scratch`).

use super::*;
use serde::{Deserialize, Serialize};

/// The kept trust's file in a chat's pack store.
const TRUST_FILE: &str = "checked.json";

/// What `checked.json` holds.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeptTrust {
    /// The log's stamp the segments were checked at.
    stamp: u64,
    /// The [`LINES`] version they were checked at. A file an earlier build kept has none, and
    /// holds lines of version 1 (it also names its `build`, read by nobody now).
    #[serde(default = "lines_before_the_field")]
    lines: u32,
    /// How many of the manifest's first segments, all sealed, were checked.
    sealed: usize,
    /// SHA-256 of their `raw_hash`es, one a line.
    sealed_hash: String,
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

/// The version of the lines a pack is made of ([`Hub::write_lines`]) that a kept trust is good
/// for. Bump it when a build writes other bytes for the same records and a reader of the pack
/// does not work them out again as it reads (module docs); a display line on a permission ask
/// is worked out again.
const LINES: u32 = 1;

/// The lines version of a kept trust written before it named one: [`LINES`] was 1 then.
fn lines_before_the_field() -> u32 {
    1
}

impl Hub {
    /// Whether chat `id`'s sealed segments in `store` are trusted at the log's stamp `stamp`:
    /// checked by this daemon, or by an earlier one (of any build) whose trust still holds
    /// (module docs), which this daemon then holds too.
    pub(in crate::hub) fn pack_trusted(&self, id: &str, store: &pack::Store, stamp: u64) -> bool {
        if self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).get(id) == Some(&stamp) {
            return true;
        }
        let kept = std::fs::read(store.root().join(TRUST_FILE))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<KeptTrust>(&bytes).ok());
        let Some(kept) = kept else { return false };
        if kept.stamp != stamp || kept.lines != LINES {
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
        let kept = sealed_hash(manifest, sealed).map(|sealed_hash| KeptTrust {
            stamp,
            lines: LINES,
            sealed,
            sealed_hash,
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

    /// Forgets the trust in chat `id`'s sealed segments, this daemon's and the kept one.
    pub(in crate::hub) fn forget_pack_trust(&self, id: &str) {
        self.pack_checked.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // The path only (`session_path`): `session_dir` of a fork writes its whole history into
        // it first, and a pack file is no record of the chat's.
        if let Some(chat) = self.store.session_path(id) {
            let pack_dir = chat.join(PACK_DIR);
            super::pack_as_it_grows::forget_pack_swept(&pack_dir);
            let _ = crate::home_fs::remove_file(pack_dir.join(TRUST_FILE));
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
        if !name.starts_with("work-") {
            continue;
        }
        let changed = entry.metadata().and_then(|m| m.modified()).ok();
        if super::transfer_out::dead_scratch(&name, changed) {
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
