//! A watcher burst that names one transcript costs that chat, not the index.
//! acpmux applies a burst each time any agent on the Mac writes a line, so a
//! full remerge of every chat (14k on a busy Mac) per line kept every idle
//! acpmux daemon at about 3% CPU.

use cmux_chat_index::{AdapterKind, ChatIndex, ChatRoot, RootSource};
use std::io::Write;
use std::path::{Path, PathBuf};

const CHATS: usize = 5000;

fn session_id(i: usize) -> String {
    format!("00000000-0000-4000-8000-{i:012}")
}

fn line(i: usize, second: usize, text: &str) -> String {
    let (m, s) = (second / 60 % 60, second % 60);
    format!(
        r#"{{"type":"user","isSidechain":false,"cwd":"/work/p{}","sessionId":"{}","timestamp":"2026-10-01T01:{m:02}:{s:02}.000Z","message":{{"role":"user","content":"{text}"}}}}"#,
        i % 50,
        session_id(i)
    )
}

fn session_file(projects: &Path, i: usize) -> PathBuf {
    projects.join(format!("-work-p{}", i % 50)).join(format!("{}.jsonl", session_id(i)))
}

fn root(projects: &Path) -> ChatRoot {
    let real = projects.canonicalize().unwrap();
    ChatRoot {
        harness: AdapterKind::ClaudeCode,
        path: projects.to_path_buf(),
        real_path: real,
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: Vec::new(),
    }
}

/// The kept order is the order a full sort gives: newest first, ties by key text.
fn assert_newest_first(index: &ChatIndex) {
    let chats = index.chats();
    let key = |c: &cmux_chat_index::IndexedChat| {
        let text = format!("{}:{}", c.entry.harness.id(), c.entry.session_id);
        (std::cmp::Reverse(c.entry.updated_ms), text)
    };
    for pair in chats.windows(2) {
        assert!(key(pair[0]) < key(pair[1]), "out of order: {:?}", (key(pair[0]), key(pair[1])));
    }
}

#[test]
fn one_transcript_write_merges_one_chat() {
    let home = tempfile::tempdir().unwrap();
    let projects = home.path().join("projects");
    for i in 0..CHATS {
        let file = session_file(&projects, i);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, format!("{}\n", line(i, i % 3600, &format!("chat {i}")))).unwrap();
    }
    let mut index = ChatIndex::new(vec![root(&projects)]);
    index.rescan_all();
    assert_eq!(index.chats().len(), CHATS);

    let file = session_file(&projects, 7);
    let mut f = std::fs::OpenOptions::new().append(true).open(&file).unwrap();
    writeln!(f, "{}", line(7, 3599, "next prompt")).unwrap();
    drop(f);

    let changes = index.paths_changed(std::slice::from_ref(&file));
    assert_eq!(changes.len(), 1, "one chat changed: {changes:?}");
    assert!(
        index.merge_visits() <= 2,
        "one transcript write merged {} root entries ({CHATS} chats); it must merge only that chat",
        index.merge_visits()
    );
    assert_eq!(index.chats().len(), CHATS);
    assert_eq!(index.chats()[0].entry.session_id, session_id(7), "the written chat is newest");
    assert_newest_first(&index);

    // A new transcript is one more chat, still merged alone.
    let new = session_file(&projects, CHATS);
    std::fs::write(&new, format!("{}\n", line(CHATS, 3599, "new chat"))).unwrap();
    let changes = index.paths_changed(&[new]);
    assert_eq!(changes.len(), 1);
    assert!(index.merge_visits() <= 2, "a new chat merged {} entries", index.merge_visits());
    assert_eq!(index.chats().len(), CHATS + 1);
    assert_newest_first(&index);

    // A deleted transcript removes that chat only.
    std::fs::remove_file(&file).unwrap();
    let changes = index.paths_changed(&[file]);
    assert!(
        matches!(changes.as_slice(), [cmux_chat_index::ChatChange::Removed { .. }]),
        "{changes:?}"
    );
    assert_eq!(index.chats().len(), CHATS);
    assert_newest_first(&index);
}

#[test]
fn same_millisecond_rewrite_updates_the_cached_chat() {
    use std::fs::{File, FileTimes};
    use std::time::{Duration, UNIX_EPOCH};

    let home = tempfile::tempdir().unwrap();
    let projects = home.path().join("projects");
    let file = session_file(&projects, 7);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    let write = |second, text, nanos| {
        std::fs::write(&file, format!("{}\n", line(7, second, text))).unwrap();
        File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_times(
                FileTimes::new().set_modified(UNIX_EPOCH + Duration::new(1_800_000_000, nanos)),
            )
            .unwrap();
    };
    write(1, "first", 100_000);
    let before = cmux_chat_index::FileStamp::of(&std::fs::metadata(&file).unwrap());
    let mut index = ChatIndex::new(vec![root(&projects)]);
    index.rescan_all();
    write(2, "other", 900_000);
    let after = cmux_chat_index::FileStamp::of(&std::fs::metadata(&file).unwrap());
    assert_eq!(before.size, after.size);
    assert_eq!(before.mtime_ms, after.mtime_ms);
    index.rescan_all();
    assert_eq!(index.chats()[0].entry.title.as_deref(), Some("other"));
    let mut fresh = ChatIndex::new(vec![root(&projects)]);
    fresh.rescan_all();
    assert_eq!(index.chats(), fresh.chats());
}

#[test]
fn a_cached_stamp_without_submillisecond_time_is_read_again() {
    use cmux_chat_index::{Change, FileStamp};
    let file = tempfile::NamedTempFile::new().unwrap();
    let now = FileStamp::of(&file.as_file().metadata().unwrap());
    let mut old = serde_json::to_value(now).unwrap();
    old.as_object_mut().unwrap().remove("mtimeNs");
    let old: FileStamp = serde_json::from_value(old).unwrap();
    assert!(matches!(Change::between(&old, &now), Change::Rewritten));
    assert_ne!(old, now, "the kept-entry fast path must refresh an older cache");
}

#[test]
fn notified_same_stamp_rewrite_refolds_past_the_cached_head() {
    use std::fs::{File, FileTimes};
    use std::time::{Duration, UNIX_EPOCH};

    let home = tempfile::tempdir().unwrap();
    let projects = home.path().join("projects");
    let file = session_file(&projects, 7);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    let head = line(7, 1, &"a".repeat(5000));
    let tail = line(7, 2, "first");
    let modified = UNIX_EPOCH + Duration::new(1_800_000_000, 100_000);
    let write = |tail: &str| {
        std::fs::write(&file, format!("{head}\n{tail}\n")).unwrap();
        File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_times(FileTimes::new().set_modified(modified))
            .unwrap();
    };
    write(&tail);
    let before = cmux_chat_index::FileStamp::of(&std::fs::metadata(&file).unwrap());
    let mut index = ChatIndex::new(vec![root(&projects)]);
    index.rescan_all();
    assert_eq!(index.chats()[0].entry.message_count, Some(2));
    write(&tail.replace("\"type\":\"user\"", "\"type\":\"noop\""));
    let after = cmux_chat_index::FileStamp::of(&std::fs::metadata(&file).unwrap());
    assert_eq!(before, after, "the event must override even an identical stamp");
    index.paths_changed(std::slice::from_ref(&file));
    assert_eq!(index.chats()[0].entry.message_count, Some(1));
    let mut fresh = ChatIndex::new(vec![root(&projects)]);
    fresh.rescan_all();
    assert_eq!(index.chats(), fresh.chats());
    std::fs::remove_file(&file).unwrap();
    std::fs::create_dir(&file).unwrap();
    index.paths_changed(std::slice::from_ref(&file));
    assert!(index.chats().is_empty(), "a directory cannot remain a cached chat");
}
