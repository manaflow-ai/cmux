use super::QuietWatch;
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::time::Duration;

fn temp_dir(name: &str) -> std::path::PathBuf {
    let stamp =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("cmux-quiet-head-{name}-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

/// A read of a watched folder's files sends nothing; a HEAD renamed over (as git writes it)
/// and a HEAD written in place each send their path.
#[test]
fn reads_send_nothing_and_head_writes_send_their_path() {
    let dir = temp_dir("reads");
    std::fs::write(dir.join("HEAD"), "ref: refs/heads/main\n").unwrap();
    std::fs::write(dir.join("config"), "[core]\n").unwrap();
    let (tx, rx) = channel();
    let watch = QuietWatch::start(tx, "quiet-head-test").unwrap();
    watch.add(&dir).unwrap();
    for _ in 0..20 {
        let _ = std::fs::read(dir.join("HEAD")).unwrap();
        let _ = std::fs::read(dir.join("config")).unwrap();
    }
    assert!(
        matches!(rx.recv_timeout(Duration::from_millis(300)), Err(RecvTimeoutError::Timeout)),
        "a read sent an event"
    );

    std::fs::write(dir.join("HEAD.lock"), "ref: refs/heads/next\n").unwrap();
    std::fs::rename(dir.join("HEAD.lock"), dir.join("HEAD")).unwrap();
    let mut paths = Vec::new();
    while let Ok(event) = rx.recv_timeout(Duration::from_millis(300)) {
        paths.extend(event.unwrap().paths);
    }
    assert!(paths.contains(&dir.join("HEAD")), "{paths:?}");

    std::fs::write(dir.join("HEAD"), "ref: refs/heads/main\n").unwrap();
    let event = rx.recv_timeout(Duration::from_secs(2)).unwrap().unwrap();
    assert!(event.paths.contains(&dir.join("HEAD")), "{event:?}");
    drop(watch);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A watched folder removed sends a `Remove` of the folder, so its values are read again.
#[test]
fn a_removed_folder_sends_its_own_path() {
    let dir = temp_dir("gone");
    let (tx, rx) = channel();
    let watch = QuietWatch::start(tx, "quiet-head-test").unwrap();
    watch.add(&dir).unwrap();
    std::fs::remove_dir(&dir).unwrap();
    let mut removed = false;
    while let Ok(event) = rx.recv_timeout(Duration::from_secs(2)) {
        let event = event.unwrap();
        if matches!(event.kind, notify::EventKind::Remove(_)) && event.paths.contains(&dir) {
            removed = true;
            break;
        }
    }
    assert!(removed, "no remove of the folder");
    drop(watch);
}
