//! The handed hosts table: the next start reads the hosts it lists with no listing of `hosts/`,
//! and lists `hosts/` again whenever the table no longer describes it.

use super::super::{
    HostRecord, PROTOCOL_MAX, PROTOCOL_MIN, PathBuf, RECORD_VERSION, load_records, record_loads,
    record_path, socket_path, write_record_atomic,
};
use super::*;
use std::os::unix::fs::PermissionsExt;

fn hosts() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("hosts");
    std::fs::create_dir(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    let table = home.path().join(FILE);
    (home, dir, table)
}

fn record(dir: &Path, session: &str) {
    let r = HostRecord {
        record_version: RECORD_VERSION,
        session_id: session.to_owned(),
        incarnation: "i".to_owned(),
        host_pid: std::process::id(),
        start_nonce: format!("{session}-nonce"),
        harness_pid: None,
        owner_token: "o".to_owned(),
        caller_token: None,
        protocol_min: PROTOCOL_MIN,
        protocol_max: PROTOCOL_MAX,
        host_build: "b".to_owned(),
        socket: socket_path(dir, session),
        claude_translator: false,
        host_level: 0,
        holder: None,
        local_chatgpt_expiry: None,
        local_kimi_expiry: None,
    };
    write_record_atomic(&record_path(dir, session), &r).unwrap();
}

/// Before: every start listed `hosts/` (twice: the store load and adoption), with the old daemon
/// already knowing which hosts it left running. Now a start after a handoff lists it never, and
/// reads the same records.
#[test]
fn a_start_after_a_handoff_reads_the_handed_hosts_without_listing_the_folder() {
    let (_home, dir, table) = hosts();
    for s in ["chat-a", "chat-b", "chat-c"] {
        record(&dir, s);
    }
    let listed = load_records(&dir).unwrap();
    write(&dir, &table, ["chat-c", "chat-a", "chat-b"].map(str::to_owned)).unwrap();

    let walks = record_loads::here();
    let ids = take(&dir, &table).expect("the table describes the folder as it is");
    let handed = load_listed(&dir, &ids).unwrap();
    assert_eq!(
        record_loads::here(),
        walks,
        "the start listed hosts/ although it was handed its hosts"
    );
    assert_eq!(handed.0, listed.0, "the handed records are the records the listing finds");
    assert!(handed.1.is_empty() && listed.1.is_empty());
    assert!(!table.exists(), "the table describes one handoff: the start that reads it removes it");
    assert_eq!(take(&dir, &table), None, "a second start lists the folder");
}

/// A record added or removed after the table was written (a daemon of an older build started in
/// between, a host ended and removed its record) makes the table stale: the start lists `hosts/`.
#[test]
fn a_table_that_no_longer_matches_the_folder_is_not_used() {
    let (_home, dir, table) = hosts();
    record(&dir, "chat-a");
    write(&dir, &table, ["chat-a".to_owned()]).unwrap();
    // The stamp is the folder's mtime: make sure the clock moves past the table's.
    std::thread::sleep(std::time::Duration::from_millis(20));
    record(&dir, "chat-new");
    assert_eq!(take(&dir, &table), None, "a host the table does not list would not be adopted");
    assert!(!table.exists());

    write(&dir, &table, ["chat-a".to_owned(), "chat-new".to_owned()]).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    crate::home_fs::remove_file(record_path(&dir, "chat-a")).unwrap();
    assert_eq!(take(&dir, &table), None);
}

/// A listed host whose record went missing reads as no record, as the listing would have it; an
/// unreadable one reads as unreadable, so adoption still holds it.
#[test]
fn a_listed_host_reads_as_its_record_says() {
    let (_home, dir, _table) = hosts();
    record(&dir, "chat-a");
    std::fs::write(record_path(&dir, "chat-bad"), b"{\"half\":").unwrap();
    std::fs::set_permissions(record_path(&dir, "chat-bad"), std::fs::Permissions::from_mode(0o600))
        .unwrap();
    let ids = ["chat-a", "chat-bad", "chat-gone"].map(str::to_owned);
    let (good, bad) = load_listed(&dir, &ids).unwrap();
    let listed = load_records(&dir).unwrap();
    assert_eq!(good, listed.0);
    assert_eq!(bad.iter().map(|b| &b.session_id).collect::<Vec<_>>(), ["chat-bad"]);
    assert_eq!(listed.1.len(), 1);
}

/// A table naming a path outside the folder is not a table this build wrote.
#[test]
fn a_table_with_a_path_for_a_session_is_not_used() {
    let (_home, dir, table) = hosts();
    write(&dir, &table, ["../escape".to_owned()]).unwrap();
    assert_eq!(take(&dir, &table), None);
}
