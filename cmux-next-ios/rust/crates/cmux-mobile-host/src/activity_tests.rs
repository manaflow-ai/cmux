use super::*;

fn entry(service: &str, decision: &str) -> Entry {
    Entry {
        at_ms: 1,
        peer: "mac-1".into(),
        kind: "mac",
        direction: "in",
        service: service.into(),
        decision: decision.into(),
        target: None,
    }
}

#[test]
fn entries_append_as_private_json_lines() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("sub/machine-activity.jsonl");
    let activity = Activity::file(path.clone());
    activity.record(entry("machine", "allowed"));
    activity.record(entry("daemon", "not_granted"));
    let text = std::fs::read_to_string(&path).unwrap();
    let lines: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[1]["service"], "daemon");
    assert_eq!(lines[1]["decision"], "not_granted");
    assert!(lines[0].get("target").is_none());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    assert_eq!(activity.recent().len(), 2);
}

#[test]
fn the_file_rotates_and_keeps_one_previous() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("machine-activity.jsonl");
    let activity = Activity::file(path.clone()).rotating_at(300);
    for _ in 0..20 {
        activity.record(entry("daemon", "not_granted"));
    }
    let previous = dir.path().join("machine-activity.1.jsonl");
    assert!(std::fs::metadata(&path).unwrap().len() < 300 + 200);
    assert!(std::fs::metadata(&previous).unwrap().len() < 300 + 200);
    let names = std::fs::read_dir(dir.path()).unwrap().count();
    assert_eq!(names, 2, "never more than the file and one previous");
}

#[test]
fn concurrent_records_lose_nothing_at_a_rotation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("machine-activity.jsonl");
    // Rotates every few lines, under eight writers at once.
    let activity = std::sync::Arc::new(Activity::file(path.clone()).rotating_at(1_000));
    let writers: Vec<_> = (0..8)
        .map(|_| {
            let activity = std::sync::Arc::clone(&activity);
            std::thread::spawn(move || {
                for _ in 0..25 {
                    activity.record(entry("daemon", "not_granted"));
                }
            })
        })
        .collect();
    for writer in writers {
        writer.join().unwrap();
    }
    let lines = |p: &std::path::Path| std::fs::read_to_string(p).unwrap_or_default().lines().count();
    let line = serde_json::to_vec(&entry("daemon", "not_granted")).unwrap().len() as u64 + 1;
    let per_file = 1_000_u64.div_ceil(line) as usize;
    // The two files hold the last writes, each file whole and at most one rotation's worth.
    let (now, previous) = (lines(&path), lines(&dir.path().join("machine-activity.1.jsonl")));
    assert!((1..=per_file).contains(&now), "{now}");
    assert_eq!(previous, per_file, "the previous file is one full rotation, never cut short");
    for line in std::fs::read_to_string(&path).unwrap().lines() {
        serde_json::from_str::<serde_json::Value>(line).unwrap();
    }
}
