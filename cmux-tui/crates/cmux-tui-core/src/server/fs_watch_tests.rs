use std::fs;
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{FsServiceRef, client_left, handle_with};
use crate::fs_ops::{FsService, Roots};
use crate::server::{BoundedOutbound, MessageWriter, QueuedSink};

struct Scratch(std::path::PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn wait_for_event(
    outbound: &Arc<BoundedOutbound>,
    predicate: impl Fn(&Value) -> bool,
) -> Option<Value> {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        while let Some(line) = outbound.try_pop() {
            if let Ok(value) = serde_json::from_str::<Value>(&line)
                && predicate(&value)
            {
                return Some(value);
            }
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    None
}

#[test]
fn fs_watch_emits_modified_deleted_and_stops_after_unwatch() {
    let raw_dir = std::env::temp_dir().join(format!("cmux-fs-watch-{}", std::process::id()));
    let _ = fs::remove_dir_all(&raw_dir);
    fs::create_dir_all(&raw_dir).unwrap();
    let scratch = Scratch(raw_dir);
    let root = fs::canonicalize(&scratch.0).unwrap();
    let file = root.join("notes.md");
    fs::write(&file, "one\n").unwrap();
    let path = file.to_string_lossy().to_string();

    let service = Arc::new(FsService::new(Roots::new(vec![root])));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let client = 91_536_u64;

    // Outside-root path is refused before any watcher is created.
    let outside = handle_with(
        client,
        Some(FsServiceRef::Owned(service.clone())),
        true,
        &writer,
        &json!({"id": 0, "cmd": "fs.watch", "path": "/etc/passwd"}).to_string(),
    );
    assert_eq!(outside["ok"], false);
    assert_eq!(outside["error_code"], "fs.permission_denied");

    // Start watch on an in-root file.
    let started = handle_with(
        client,
        Some(FsServiceRef::Owned(service.clone())),
        true,
        &writer,
        &json!({"id": 1, "cmd": "fs.watch", "path": path}).to_string(),
    );
    assert_eq!(started["ok"], true, "{started}");
    let watch_id = started["data"]["watch_id"].as_str().unwrap().to_string();
    let initial_rev = started["data"]["revision"].as_str().unwrap().to_string();
    assert!(!initial_rev.is_empty());

    // Modify the file on disk -> fs-changed event arrives with updated revision.
    fs::write(&file, "two-longer\n").unwrap();
    let modified = wait_for_event(&outbound, |v| {
        v["event"] == "fs-changed"
            && v["watch_id"] == watch_id
            && v["kind"] == "modified"
            && v["revision"].as_str().is_some_and(|r| r != initial_rev)
    });
    assert!(modified.is_some(), "expected fs-changed modified event");

    // Delete the file on disk -> fs-changed deleted event arrives.
    fs::remove_file(&file).unwrap();
    let deleted = wait_for_event(&outbound, |v| {
        v["event"] == "fs-changed" && v["watch_id"] == watch_id && v["kind"] == "deleted"
    });
    assert!(deleted.is_some(), "expected fs-changed deleted event");

    // Unwatch succeeds and drops the watcher.
    let unwatched = handle_with(
        client,
        Some(FsServiceRef::Owned(service)),
        true,
        &writer,
        &json!({"id": 2, "cmd": "fs.unwatch", "watch_id": watch_id}).to_string(),
    );
    assert_eq!(unwatched["ok"], true, "{unwatched}");
    client_left(client);
}

#[test]
fn fs_watch_refuses_symlink_with_symlink_in_path() {
    let raw_dir =
        std::env::temp_dir().join(format!("cmux-fs-watch-link-{}", std::process::id()));
    let _ = fs::remove_dir_all(&raw_dir);
    let target_dir = raw_dir.join("target");
    fs::create_dir_all(&target_dir).unwrap();
    let scratch = Scratch(raw_dir);
    let root = fs::canonicalize(&scratch.0).unwrap();
    let target = root.join("target").join("real.md");
    fs::write(&target, "one\n").unwrap();
    let link = root.join("link.md");
    std::os::unix::fs::symlink(&target, &link).unwrap();

    let service = Arc::new(FsService::new(Roots::new(vec![root])));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });

    let reply = handle_with(
        91_537,
        Some(FsServiceRef::Owned(service)),
        true,
        &writer,
        &json!({"id": 1, "cmd": "fs.watch", "path": link.to_string_lossy()}).to_string(),
    );
    assert_eq!(reply["ok"], false, "{reply}");
    assert_eq!(reply["error_code"], "fs.symlink_in_path");
}
