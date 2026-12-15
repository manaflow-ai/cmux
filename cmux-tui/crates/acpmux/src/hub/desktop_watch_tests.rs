use super::*;
use std::time::Duration;

fn scratch(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("acpmux-desktop-watch-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // Events name real paths (macOS's temp folder is a link).
    std::fs::canonicalize(&dir).unwrap()
}

#[test]
fn a_missing_session_folder_is_watched_through_the_app_home_and_no_further() {
    let dir = scratch("watched");
    let claude = dir.join("claude");
    let sessions = claude.join("sessions");
    let codex_locks = dir.join("codex").join("thread-writer-locks");
    let dirs = [sessions.clone(), codex_locks];
    // Neither app is installed: nothing is watched (never the folder above the homes).
    assert!(watched(&dirs).is_empty());
    std::fs::create_dir_all(&claude).unwrap();
    assert_eq!(watched(&dirs), vec![claude.clone()], "the home stands in for the folder");
    std::fs::create_dir_all(&sessions).unwrap();
    assert_eq!(watched(&dirs), vec![sessions], "the folder itself once it exists");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The repro for the poll this replaced: a session that opens or closes (an entry made or
/// removed in the app's folder) wakes the loop, and nothing does while the folder is still.
#[tokio::test]
async fn an_entry_made_or_removed_wakes_the_loop_and_a_still_folder_does_not() {
    let dir = scratch("wake");
    let sessions = dir.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let (signal, mut woke) = crate::hub::harness_watch::wake_slot();
    let mut watch = DesktopWatch::new(signal);
    watch.follow(std::slice::from_ref(&sessions));
    let quiet = tokio::time::timeout(Duration::from_millis(400), woke.recv()).await;
    assert!(quiet.is_err(), "a still folder woke the loop");
    let entry = sessions.join("4242.json");
    std::fs::write(&entry, "{}").unwrap();
    let made = tokio::time::timeout(Duration::from_secs(10), woke.recv()).await;
    assert_eq!(made, Ok(Some(())), "an entry made did not wake the loop");
    // The events of that write settle before the next one is counted.
    tokio::time::sleep(Duration::from_millis(300)).await;
    while woke.try_recv().is_ok() {}
    std::fs::remove_file(&entry).unwrap();
    let removed = tokio::time::timeout(Duration::from_secs(10), woke.recv()).await;
    assert_eq!(removed, Ok(Some(())), "an entry removed did not wake the loop");
    // Stopped: no folder is watched, so a later entry wakes nothing.
    watch.stop();
    tokio::time::sleep(Duration::from_millis(300)).await;
    while woke.try_recv().is_ok() {}
    std::fs::write(&entry, "{}").unwrap();
    let stopped = tokio::time::timeout(Duration::from_millis(400), woke.recv()).await;
    assert!(stopped.is_err(), "a stopped watch woke the loop");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The session folder made after the watch (Claude Code's first session on this machine): the
/// home's watch sees it made, and the next follow moves the watch onto it.
#[tokio::test]
async fn a_folder_made_later_is_followed() {
    let dir = scratch("later");
    let sessions = dir.join("sessions");
    let (signal, mut woke) = crate::hub::harness_watch::wake_slot();
    let mut watch = DesktopWatch::new(signal);
    watch.follow(std::slice::from_ref(&sessions));
    std::fs::create_dir_all(&sessions).unwrap();
    let made = tokio::time::timeout(Duration::from_secs(10), woke.recv()).await;
    assert_eq!(made, Ok(Some(())), "the folder's creation did not wake the loop");
    watch.follow(std::slice::from_ref(&sessions));
    tokio::time::sleep(Duration::from_millis(300)).await;
    while woke.try_recv().is_ok() {}
    std::fs::write(sessions.join("7.json"), "{}").unwrap();
    let entry = tokio::time::timeout(Duration::from_secs(10), woke.recv()).await;
    assert_eq!(entry, Ok(Some(())), "an entry in the folder made later did not wake the loop");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Replacing a folder at the same path must move the vnode watch onto the new inode.
/// Repeat the replacement to catch a watcher that heals only the first transition.
#[cfg(unix)]
#[tokio::test]
async fn a_replaced_folder_at_the_same_path_is_followed() {
    let dir = scratch("replacement");
    let sessions = dir.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let (signal, mut woke) = crate::hub::harness_watch::wake_slot();
    let mut watch = DesktopWatch::new(signal);
    watch.follow(std::slice::from_ref(&sessions));

    for generation in 0..3 {
        std::fs::rename(&sessions, dir.join(format!("retired-{generation}"))).unwrap();
        std::fs::create_dir(&sessions).unwrap();
        watch.follow(std::slice::from_ref(&sessions));

        // Drain rename/create notifications so only an entry in the replacement can pass.
        tokio::time::sleep(Duration::from_millis(300)).await;
        while woke.try_recv().is_ok() {}
        std::fs::write(sessions.join("7.json"), "{}").unwrap();
        let entry = tokio::time::timeout(Duration::from_secs(10), woke.recv()).await;
        assert_eq!(entry, Ok(Some(())), "an entry in replacement {generation} was missed");
    }

    tokio::time::sleep(Duration::from_millis(300)).await;
    while woke.try_recv().is_ok() {}
    watch.follow(std::slice::from_ref(&sessions));
    let quiet = tokio::time::timeout(Duration::from_millis(400), woke.recv()).await;
    assert!(quiet.is_err(), "an unchanged replacement folder woke the loop");
    watch.stop();
    let _ = std::fs::remove_dir_all(&dir);
}
