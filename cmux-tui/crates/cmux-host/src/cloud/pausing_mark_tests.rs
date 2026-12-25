use super::pausing_mark::{FRESH, MarkWatch};
use std::time::{Duration, SystemTime};

#[test]
fn a_new_fresh_mark_is_acted_on_once() {
    let now = SystemTime::now();
    let mut watch = MarkWatch::default();
    assert!(!watch.fresh(None, now));
    let mark = now - Duration::from_secs(1);
    assert!(watch.fresh(Some(mark), now));
    assert!(!watch.fresh(Some(mark), now), "the same pause twice");
    assert!(watch.fresh(Some(now), now), "the next pause");
}

#[test]
fn a_stale_mark_is_an_old_pause() {
    let now = SystemTime::now();
    let mut watch = MarkWatch::default();
    assert!(!watch.fresh(Some(now - FRESH - Duration::from_secs(1)), now));
}

#[test]
fn a_mark_from_before_the_process_is_not_this_ones() {
    let dir = std::env::temp_dir().join(format!("cmux-host-pausing-mark-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("cmux-pausing");
    std::fs::write(&path, "1").unwrap();
    let mut watch = MarkWatch::new(&path);
    let mark = std::fs::metadata(&path).unwrap().modified().unwrap();
    assert!(!watch.fresh(Some(mark), SystemTime::now()));
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(target_os = "linux")]
#[test]
fn inotify_wakes_immediately_and_ignores_siblings_and_prior_mark() {
    use std::sync::mpsc;

    let dir = tempfile::tempdir().unwrap();
    let mark = dir.path().join("cmux-pausing");
    std::fs::File::create(&mark)
        .unwrap()
        .set_modified(SystemTime::now() - Duration::from_secs(5))
        .unwrap();

    let (tx, rx) = mpsc::channel();
    let mark_for_thread = mark.clone();
    let handle = std::thread::spawn(move || {
        super::pausing_mark::linux_watch::watch(
            &mark_for_thread,
            Duration::from_secs(3600),
            move || {
                let _ = tx.send(());
                false
            },
        );
    });

    std::thread::sleep(Duration::from_millis(20));
    std::fs::write(dir.path().join("unrelated"), b"x").unwrap();
    assert!(
        rx.recv_timeout(Duration::from_millis(50)).is_err(),
        "unrelated sibling writes must not wake the pausing-mark hook"
    );

    let tmp = dir.path().join("cmux-pausing.tmp");
    std::fs::File::create(&tmp)
        .unwrap()
        .set_modified(SystemTime::now() + Duration::from_secs(1))
        .unwrap();
    std::fs::rename(&tmp, &mark).unwrap();

    rx.recv_timeout(Duration::from_secs(2))
        .expect("inotify must wake immediately on pausing mark rename");
    handle.join().unwrap();
}
