//! A running `serve` ends once its state directory is gone.
//!
//! The link holds this machine's WireGuard key lock (`key_lock.rs`) for its whole life. On
//! 2026-12-08, on a Mac, an app reopen removed `<CMUX_TUI_STATE_DIR>/link` while its `serve`
//! went on running under launchd. With no state there, the link serves nothing anyone can reach
//! (`link status` reads `{"running":false}`). It still held `~/.acpmux/wg-key.lock`, so acpmux's
//! hub carrier stayed off at every daemon start ("another process holds this machine's node key").
//! Every relay dial to the machine was refused. A link whose state directory is gone now stops,
//! and that frees the lock. acpmux reclaims the lock from such a link too (acpmux
//! `hub_carrier_orphan_link.rs`), for builds that came before this one.

use std::path::PathBuf;
use std::time::Duration;

/// How often a running link looks for its state directory.
pub(super) const EVERY: Duration = Duration::from_secs(5);
/// How many looks in a row must find it missing, so that one rename in passing never stops a link.
const MISSES: u32 = 2;

/// Resolves once `dir` has been missing for [`MISSES`] looks in a row, `every` apart; never
/// resolves while it exists. A look that cannot tell (any error but not-found) counts as present.
pub(super) async fn removed(dir: PathBuf, every: Duration) {
    let mut missed = 0;
    loop {
        tokio::time::sleep(every).await;
        let at = dir.clone();
        let gone = tokio::task::spawn_blocking(move || {
            let looked = std::fs::symlink_metadata(&at);
            matches!(looked, Err(e) if e.kind() == std::io::ErrorKind::NotFound)
        })
        .await
        .unwrap_or(false);
        missed = if gone { missed + 1 } else { 0 };
        if missed >= MISSES {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir()
            .join(format!("cmux-link-state-watch-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[tokio::test]
    async fn a_removed_state_dir_ends_the_wait() {
        let dir = temp("removed");
        let watch = tokio::spawn(removed(dir.clone(), Duration::from_millis(20)));
        tokio::time::sleep(Duration::from_millis(60)).await;
        assert!(!watch.is_finished(), "ended while the state directory existed");
        std::fs::remove_dir_all(&dir).unwrap();
        tokio::time::timeout(Duration::from_secs(5), watch)
            .await
            .expect("still waiting after the state directory was removed")
            .unwrap();
    }

    #[tokio::test]
    async fn a_present_state_dir_never_ends_it() {
        let dir = temp("present");
        let ended = tokio::time::timeout(
            Duration::from_millis(200),
            removed(dir.clone(), Duration::from_millis(10)),
        )
        .await;
        assert!(ended.is_err(), "ended while the state directory existed");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
