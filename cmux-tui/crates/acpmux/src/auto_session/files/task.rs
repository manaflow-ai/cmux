//! The loop of one chat's file sync.

use std::path::Path;
use std::time::Duration;

use notify::{RecursiveMode, Watcher as _};
use tokio::sync::mpsc;

use super::engine::Engine;
use super::remote::Remote;

/// How long the laptop's changes are collected before a round runs.
const DEBOUNCE: Duration = Duration::from_millis(120);
/// A round runs this often with no event at all: a watcher that missed a change costs this much.
const SAFETY: Duration = Duration::from_secs(5);
/// How long one held request to the machine waits for a change.
const HOLD_SECS: u64 = 20;
/// A folder the machine has not taken in yet is looked for this often.
const MISSING: Duration = Duration::from_secs(3);
const BACKOFF_FIRST: Duration = Duration::from_secs(1);
const BACKOFF_MAX: Duration = Duration::from_secs(30);

/// A watcher of the laptop's folder that sends a unit for every change that is not in `.git`.
/// None when the system gave none: the safety round then is the only trigger on this side.
fn watch(root: &Path) -> Option<(notify::RecommendedWatcher, mpsc::UnboundedReceiver<()>)> {
    let (tx, rx) = mpsc::unbounded_channel();
    let top = root.to_owned();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        let Ok(event) = event else {
            let _ = tx.send(());
            return;
        };
        let inside_git = event.paths.iter().all(|p| {
            p.strip_prefix(&top).is_ok_and(|rel| rel.components().any(|c| c.as_os_str() == ".git"))
        });
        if !inside_git || event.paths.is_empty() {
            let _ = tx.send(());
        }
    })
    .ok()?;
    watcher.watch(root, RecursiveMode::Recursive).ok()?;
    Some((watcher, rx))
}

/// Runs rounds until dropped: after each, it waits for the first of the laptop's folder changing,
/// the machine's folder changing, or the safety time.
pub(crate) async fn drive<R: Remote>(mut engine: Engine<R>, root: &Path) {
    let watching = watch(root);
    let (_watcher, mut local) = match watching {
        Some((w, rx)) => (Some(w), rx),
        None => (None, mpsc::unbounded_channel().1),
    };
    let mut failures: u32 = 0;
    loop {
        // Events so far are covered by the round's own scan, which starts after this; an event
        // that comes while the round runs stays queued and wakes the next one. No event is
        // dropped unseen.
        while local.try_recv().is_ok() {}
        let wait = match engine.round().await {
            Ok(out) if out.missing => MISSING,
            Ok(out) => {
                failures = 0;
                if !out.conflicts.is_empty() {
                    tracing::info!(
                        "auto session: both sides changed {} file(s); both versions are kept as .cmux-sync-conflict",
                        out.conflicts.len()
                    );
                }
                if out.moved() {
                    // What a round did changes the folders: look again at once.
                    if out.deferred > 0 {
                        // A file someone is writing now: give the writer a moment.
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                    Duration::ZERO
                } else {
                    // Quiet: hold a request on the machine, and wake on the laptop's own events.
                    let sig = out.sig;
                    tokio::select! {
                        changed = engine.remote.wait(&sig, HOLD_SECS) => {
                            if changed.is_err() {
                                tokio::time::sleep(BACKOFF_FIRST).await;
                            }
                        }
                        got = local.recv() => {
                            if got.is_some() {
                                tokio::time::sleep(DEBOUNCE).await;
                            }
                        }
                        () = tokio::time::sleep(SAFETY) => {}
                    }
                    Duration::ZERO
                }
            }
            Err(error) => {
                failures = failures.saturating_add(1);
                let backoff =
                    (BACKOFF_FIRST * 2u32.saturating_pow(failures.min(6) - 1)).min(BACKOFF_MAX);
                tracing::debug!(
                    "auto session: the folder sync round failed ({failures}): {error:#}"
                );
                backoff
            }
        };
        if !wait.is_zero() {
            tokio::select! {
                () = tokio::time::sleep(wait) => {}
                got = local.recv() => {
                    if got.is_some() {
                        tokio::time::sleep(DEBOUNCE).await;
                    }
                }
            }
        }
    }
}
