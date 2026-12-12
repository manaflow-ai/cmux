use super::*;

const DAY: Duration = Duration::from_secs(24 * 60 * 60);

/// A bundle `id` in `bundles` whose manifest was written `age` before `now`.
fn bundle(bundles: &Path, id: &str, now: SystemTime, age: Duration) {
    let dir = bundles.join(id);
    std::fs::create_dir_all(dir.join("events")).unwrap();
    std::fs::write(dir.join("events").join("000001.ndjson"), b"{}\n").unwrap();
    std::fs::write(dir.join("manifest.json"), b"{\"schema\":\"acpmux.bundle.v1\"}").unwrap();
    let f = std::fs::File::options().write(true).open(dir.join("manifest.json")).unwrap();
    f.set_modified(now - age).unwrap();
}

fn held(sessions: &Path, id: &str) {
    std::fs::create_dir_all(sessions.join(id)).unwrap();
    std::fs::write(sessions.join(id).join("session.json"), b"{}").unwrap();
}

#[test]
fn a_held_chats_bundle_goes_after_a_week_any_bundle_after_a_month() {
    let tmp = tempfile::tempdir().unwrap();
    let (bundles, sessions) = (tmp.path().join("bundles"), tmp.path().join("sessions"));
    let now = SystemTime::now();
    bundle(&bundles, "held-old", now, 8 * DAY);
    held(&sessions, "held-old");
    bundle(&bundles, "held-new", now, 2 * DAY);
    held(&sessions, "held-new");
    bundle(&bundles, "alone-mid", now, 20 * DAY);
    bundle(&bundles, "alone-old", now, 31 * DAY);
    // No manifest yet: an export still writing.
    std::fs::create_dir_all(bundles.join("writing").join("events")).unwrap();
    std::fs::write(bundles.join("a-file.tar"), b"x").unwrap();

    let swept = sweep(&bundles, &sessions, now);

    assert_eq!(swept.removed, 2);
    assert!(swept.bytes > 0);
    for gone in ["held-old", "alone-old"] {
        assert!(!bundles.join(gone).exists(), "{gone} kept");
    }
    for kept in ["held-new", "alone-mid", "writing", "a-file.tar"] {
        assert!(bundles.join(kept).exists(), "{kept} removed");
    }
    // The chats themselves are never touched.
    assert!(sessions.join("held-old").join("session.json").exists());
}

#[test]
fn no_bundles_folder_is_nothing_to_do() {
    let tmp = tempfile::tempdir().unwrap();
    let swept = sweep(&tmp.path().join("bundles"), &tmp.path().join("sessions"), SystemTime::now());
    assert_eq!(swept, Swept::default());
}
