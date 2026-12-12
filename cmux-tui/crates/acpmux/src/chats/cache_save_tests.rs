//! How often the chat index cache (`chat-index/v1.json`) is rewritten while agents start chats.
//! Each write rewrites the whole file and syncs it; on 2026-12-06 it held about 23.5 MB, and one
//! NIGHTLY daemon dirtied 8.6 GB of file-backed memory in an hour (2.4 MB/s, a macOS "disk writes"
//! report) writing it on every new chat. The cache is correct from any saved state, so a new chat
//! waits for the timed write; a chat gone leaves it at once.
//! `RUSTFLAGS="--cfg acpmux_tests_rest" cargo test -p acpmux --lib cache_save -- --nocapture`.

use super::*;
use std::sync::Arc;

/// Chats agents start in one burst: one per paths change, as the watcher hands them on.
const NEW_CHATS: usize = 200;

fn session(dir: &Path, i: usize) -> PathBuf {
    let file = dir.join(format!("00000000-0000-4000-8000-{i:012}.jsonl"));
    let line = format!(
        r#"{{"type":"user","isSidechain":false,"cwd":"/work/app","sessionId":"00000000-0000-4000-8000-{i:012}","timestamp":"2026-12-06T10:00:00.000Z","message":{{"role":"user","content":"chat {i}"}}}}"#
    );
    std::fs::write(&file, format!("{line}\n")).expect("transcript");
    file
}

/// The cache's file, by inode: each write renames a new file over it.
#[cfg(unix)]
fn written(cache: &Path) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::metadata(cache).expect("cache");
    (meta.ino(), meta.len())
}

/// Rewrites of the cache seen so far, by its inode.
#[cfg(unix)]
struct Rewrites {
    inode: u64,
    count: usize,
    bytes: u64,
}

#[cfg(unix)]
impl Rewrites {
    fn check(&mut self, cache: &Path) {
        let (inode, len) = written(cache);
        if inode != self.inode {
            self.inode = inode;
            self.count += 1;
            self.bytes += len;
        }
    }
}

#[cfg(unix)]
#[test]
fn new_chats_wait_for_the_timed_cache_write_and_a_gone_chat_leaves_it_at_once() {
    // Under /tmp, not the temp dir: a worker's temp dir may be on another volume, never a chat root.
    let home = tempfile::tempdir_in("/tmp").expect("synthetic home");
    let root = home.path().canonicalize().expect("home");
    let projects = root.join(".claude/projects/-work-app");
    std::fs::create_dir_all(&projects).expect("project store");
    session(&projects, 0);
    let sources = ChatSources {
        home: root.clone(),
        acpmux_home: root.join("test-daemon-state"),
        env: Arc::new(|_| None),
        launch_roots: Vec::new(),
        user_roots: Vec::new(),
    };
    let service = ChatService::start(sources);
    let cache = root.join("test-daemon-state/chat-index/v1.json");
    let mut seen = Rewrites { inode: written(&cache).0, count: 0, bytes: 0 };
    let mut files = Vec::new();
    for i in 1..=NEW_CHATS {
        let file = session(&projects, i);
        service.paths_changed(std::slice::from_ref(&file), false);
        seen.check(&cache);
        files.push(file);
    }
    assert_eq!(
        lock(&service.state).index.chats().len(),
        NEW_CHATS + 1,
        "every new chat is indexed"
    );
    let (count, bytes) = (seen.count, seen.bytes);
    eprintln!("CACHE-WRITES new_chats={NEW_CHATS} rewrites={count} bytes={bytes}");
    assert_eq!(count, 0, "{count} cache rewrites ({bytes} bytes) for {NEW_CHATS} new chats");

    // A chat gone leaves the cache at once: its title is not kept on disk past it.
    std::fs::remove_file(&files[0]).expect("remove a transcript");
    service.paths_changed(std::slice::from_ref(&files[0]), false);
    seen.check(&cache);
    assert_eq!(seen.count - count, 1, "a gone chat did not leave the cache at once");
    let kept = std::fs::read_to_string(&cache).expect("cache");
    assert!(
        !kept.contains("00000000-0000-4000-8000-000000000001"),
        "the gone chat is still in the cache"
    );
    assert!(
        kept.contains("00000000-0000-4000-8000-000000000002"),
        "the new chats are in the cache"
    );
}
