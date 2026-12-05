//! The bound on the kept prompt images (`prompt_images.rs`): Leo, 2026-11-05, on the pasted images
//! a chat keeps: "am I just getting infinitely stored things?" ... "how should we store them?".
//!
//! Each image is kept once under `<ACPMUX_HOME>/attachments`, named by its SHA-256, and every
//! prompt record (`user_message`, `queued`, `queue_updated`) names the ids it sent. Until this
//! sweep nothing ever deleted one, so a deleted chat's images stayed for good.
//!
//! Once an hour, at low priority, [`Hub::start_image_sweep`] reads which ids any chat's log still
//! names (`referenced`, from the log's kind index: it reads only the prompt records, so it is
//! also the rebuild of the reference set from the logs, with nothing to keep in step with a
//! write or a delete) and then [`sweep`] deletes:
//! - an image no chat names that was written or last named by a prompt more than [`GRACE`] ago;
//! - when the folder is still over `imagesMaxMb` (default 5 GiB, 0 for no cap), more of the
//!   images no chat names, oldest first, until it is under (none younger than [`EVICT_MIN_AGE`],
//!   so an image whose prompt is still being written is left alone).
//!
//! An image a chat names is never deleted, whatever the cap says, so no chat loses one. Any doubt
//! about which images the chats name (a chat the store could not read, or one moved off this
//! machine) ends the pass with nothing deleted.

use super::prompt_images::{NAMING_KINDS, ids_named_by, kept_dir, valid_id};
use crate::store::Store;
use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

/// How long an image no chat names is kept: a deleted chat's images, or one a person may undo.
pub(crate) const GRACE: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// The youngest image the cap may delete.
const EVICT_MIN_AGE: Duration = Duration::from_secs(60 * 60);
/// How often the sweep runs, and how long after the daemon starts it first does.
const EVERY: Duration = Duration::from_secs(60 * 60);
const FIRST: Duration = Duration::from_secs(10 * 60);

/// What one [`sweep`] did.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Swept {
    /// Images deleted for being unnamed past the grace.
    pub aged: usize,
    /// Images deleted to bring the folder under the cap.
    pub evicted: usize,
    /// Bytes those deletions freed.
    pub freed: u64,
}

/// The ids every chat's log names, read from the prompt records only. An error when any chat
/// cannot be read whole: deleting on a partial answer could delete a chat's image.
pub(crate) fn referenced(store: &dyn Store) -> anyhow::Result<HashSet<String>> {
    let mut ids = HashSet::new();
    let chats = store.list()?;
    let unread = store.unlisted();
    anyhow::ensure!(unread.is_empty(), "{} chats' records could not be listed", unread.len());
    for chat in chats {
        // A cold or offloaded log is read from elsewhere: reading it here would pull it back.
        anyhow::ensure!(
            !store.is_cold(&chat.id) && !store.offloaded(&chat.id),
            "chat {} is off this machine",
            chat.id
        );
        store.scan_kinds_strict(&chat.id, &NAMING_KINDS, &mut |record| {
            ids.extend(ids_named_by(&record.kind, &record.msg));
            true
        })?;
    }
    Ok(ids)
}

struct Kept {
    id: String,
    size: u64,
    modified: SystemTime,
}

/// Deletes from `dir` the images `referenced` does not name, by the module docs. `cap` is the most
/// the folder may hold (None for no cap). Blocking: run it off the runtime.
pub(crate) fn sweep(
    dir: &Path,
    referenced: &HashSet<String>,
    now: SystemTime,
    grace: Duration,
    cap: Option<u64>,
) -> Swept {
    let mut kept = Vec::new();
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let Some(id) = entry.file_name().to_str().map(str::to_owned) else { continue };
        // Only a whole image: a `.partial` or any other name is not this sweep's.
        let Ok(meta) = entry.metadata() else { continue };
        if !valid_id(&id) || !meta.is_file() {
            continue;
        }
        let Ok(modified) = meta.modified() else { continue };
        kept.push(Kept { id, size: meta.len(), modified });
    }
    let age = |item: &Kept| now.duration_since(item.modified).unwrap_or_default();
    let mut swept = Swept::default();
    let mut total: u64 = kept.iter().map(|item| item.size).sum();
    let remove = |item: &Kept| {
        // Looked at again just before: a prompt that named it since the pass began freshened it.
        let path = dir.join(&item.id);
        let fresh = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .is_ok_and(|at| at != item.modified);
        !fresh && crate::home_fs::remove_file(&path).is_ok()
    };
    let mut left = Vec::new();
    for item in kept {
        if !referenced.contains(&item.id) && age(&item) >= grace && remove(&item) {
            swept.aged += 1;
            swept.freed += item.size;
            total -= item.size;
        } else {
            left.push(item);
        }
    }
    if let Some(cap) = cap.filter(|cap| total > *cap) {
        let mut unnamed: Vec<&Kept> = left
            .iter()
            .filter(|item| !referenced.contains(&item.id) && age(item) >= EVICT_MIN_AGE)
            .collect();
        unnamed.sort_by_key(|item| item.modified);
        for item in unnamed {
            if total <= cap {
                break;
            }
            if remove(item) {
                swept.evicted += 1;
                swept.freed += item.size;
                total -= item.size;
            }
        }
    }
    swept
}

impl super::Hub {
    /// The hourly sweep (module docs). `imagesMaxMb` is read at each pass, so a config reload
    /// applies from the next.
    pub fn start_image_sweep(self: &Arc<Self>) {
        let hub = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(FIRST).await;
            let mut every = tokio::time::interval(EVERY);
            every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                every.tick().await;
                let Some(hub) = hub.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                let cap = hub.config.read().await.images_cap();
                let pass = {
                    let hub = hub.clone();
                    tokio::task::spawn_blocking(move || {
                        let named = referenced(&*hub.store)?;
                        Ok::<_, anyhow::Error>(sweep(
                            &kept_dir(),
                            &named,
                            SystemTime::now(),
                            GRACE,
                            cap,
                        ))
                    })
                };
                match pass.await {
                    Ok(Ok(Swept { aged: 0, evicted: 0, .. })) => {}
                    Ok(Ok(done)) => tracing::info!(?done, "deleted kept images no chat names"),
                    Ok(Err(e)) => tracing::warn!("the image sweep deleted nothing: {e}"),
                    Err(e) => tracing::warn!("the image sweep failed: {e}"),
                }
            }
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "image_sweep_tests.rs"]
mod tests;
