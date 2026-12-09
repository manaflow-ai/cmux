use std::path::{Path, PathBuf};

use super::super::record::{Kept, Promoted, Record};
use super::{Change, NOT_CANDIDATE, decide, keeps_root};

fn kept(promoted: bool) -> Record {
    Record {
        mode: Kept::Copy,
        machine: Some("m".into()),
        url: None,
        head: None,
        index: None,
        work: None,
        stash: None,
        stash_known: false,
        filling: None,
        hop: None,
        snapshot: None,
        promoted: promoted.then(|| Promoted { at: 1, reason: "source_missing".into() }),
    }
}

const GONE: Option<&str> = Some("source_missing");

#[test]
fn only_a_candidate_is_promoted_and_the_rest_say_why() {
    let set = decide(Some(&kept(false)), false, GONE, false, 7).unwrap();
    assert_eq!(set, Change::Set(Promoted { at: 7, reason: "source_missing".into() }));

    for (local_exists, reason, says) in [
        (false, None, "whole"),
        (false, Some("other"), "not because its source went away"),
        (true, GONE, "still on this Mac"),
    ] {
        let error = decide(Some(&kept(false)), local_exists, reason, false, 7).unwrap_err();
        assert_eq!(error.code, NOT_CANDIDATE);
        assert!(error.message.contains(says), "{}", error.message);
    }
    let none = decide(None, false, GONE, false, 7).unwrap_err();
    assert_eq!(none.code, "seed.no_previous");
}

#[test]
fn promote_and_undo_are_idempotent() {
    assert_eq!(decide(Some(&kept(true)), false, GONE, false, 7).unwrap(), Change::Unchanged);
    // A folder back at the old path stays promoted: promoting again changes nothing.
    assert_eq!(decide(Some(&kept(true)), true, None, false, 7).unwrap(), Change::Unchanged);
    assert_eq!(decide(Some(&kept(true)), true, None, true, 7).unwrap(), Change::Clear);
    assert_eq!(decide(Some(&kept(false)), true, None, true, 7).unwrap(), Change::Unchanged);
    assert_eq!(decide(None, true, None, true, 7).unwrap_err().code, "seed.no_previous");
}

#[test]
fn an_older_record_reads_unpromoted_and_an_unpromoted_one_writes_no_field() {
    let old = r#"{"mode":"copy","machine":"m"}"#;
    let read: Record = serde_json::from_str(old).unwrap();
    assert_eq!(read.promoted, None);
    assert!(!serde_json::to_string(&read).unwrap().contains("promoted"));
    let promoted = serde_json::to_string(&kept(true)).unwrap();
    assert!(promoted.contains(r#""promoted":{"at":1,"reason":"source_missing"}"#), "{promoted}");
    // An older reader ignores the field: the record still reads (no deny_unknown_fields).
    let with_more = promoted.replace(r#""promoted""#, r#""later":1,"promoted""#);
    assert!(serde_json::from_str::<Record>(&with_more).unwrap().promoted.is_some());
}

/// The child's part of [`a_promoted_pair_refuses_both_pushes_before_they_dial`].
fn refusals(folder: &Path, remote: &str) -> (String, String) {
    let socket = folder.join("no-such.sock");
    let since = super::super::push_since_last(&socket, folder, remote).err().unwrap();
    let copy = crate::link::sync_cli::push(&socket, folder, remote).err().unwrap();
    (super::super::failure_code(&since), crate::link::sync_cli::push_failure(&copy).0)
}

/// `seed push --since-last` and `sync push` of a promoted pair answer `seed.promoted` with a
/// socket nothing listens on, whether or not a folder is back at the old path; `--undo` gives
/// back the old answers (`source_folder_missing` for a deleted folder). Run in a child for its
/// own state folder.
#[test]
fn a_promoted_pair_refuses_both_pushes_before_they_dial() {
    const CHILD: &str = "CMUX_PROMOTE_TEST_CHILD";
    const REMOTE: &str = "/home/w/app";
    if std::env::var_os(CHILD).is_some() {
        let work = PathBuf::from(std::env::var_os("CMUX_PROMOTE_TEST_FOLDER").unwrap());
        let folder = work.join("app");
        std::fs::create_dir(&folder).unwrap();
        let resolved = std::fs::canonicalize(&folder).unwrap();
        super::super::record::save(&resolved, REMOTE, &kept(true)).unwrap();

        // A folder back at the old path is still refused.
        let promoted = "seed.promoted".to_string();
        assert_eq!(refusals(&folder, REMOTE), (promoted.clone(), promoted.clone()));
        let message = super::refusal(&folder, REMOTE).unwrap().to_string();
        assert!(message.contains("is now the source"), "{message}");

        // Deleted: still refused, ahead of source_folder_missing.
        std::fs::remove_dir(&folder).unwrap();
        assert_eq!(refusals(&resolved, REMOTE), (promoted.clone(), promoted));
        // Another machine folder of the same folder is not refused.
        assert!(super::refusal(&resolved, "/home/w/other").is_none());

        // --undo, which needs no socket, clears it and deletes nothing.
        let (line, code) = super::run(None, &resolved, REMOTE, true);
        assert_eq!((code, line["promoted"].as_bool()), (0, Some(false)), "{line}");
        assert!(super::refusal(&resolved, REMOTE).is_none());
        let missing = "source_folder_missing".to_string();
        assert_eq!(refusals(&resolved, REMOTE), (missing.clone(), missing));
        assert!(super::super::record::load(&resolved, REMOTE).unwrap().is_some());
        let (line, _) = super::run(None, &resolved, REMOTE, true);
        assert_eq!(line["unchanged"].as_bool(), Some(true), "{line}");
        return;
    }
    let state = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("a_promoted_pair_refuses_both_pushes_before_they_dial")
        .arg("--nocapture")
        .env("CMUX_TUI_STATE_DIR", state.path())
        .env("CMUX_PROMOTE_TEST_FOLDER", work.path())
        .env(CHILD, "1")
        .status()
        .unwrap();
    assert!(status.success(), "the child's checks failed");
}

#[test]
fn parses_promote_with_a_socket_and_undo_without_one() {
    use super::super::{Command, parse};
    let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
    let Some(Command::Promote { socket, local, remote, undo, store: None }) =
        parse(&args(&["promote", "--socket", "/s", "/a", "/home/w/a/"]))
    else {
        panic!("promote");
    };
    assert_eq!(
        (socket.as_deref(), local.to_str(), remote.as_str(), undo),
        (Some(Path::new("/s")), Some("/a"), "/home/w/a", false)
    );
    assert!(matches!(
        parse(&args(&["promote", "--undo", "/a", "/b"])),
        Some(Command::Promote { socket: None, undo: true, .. })
    ));
    assert!(parse(&args(&["promote", "/a", "/b"])).is_none(), "promote needs a socket");
    assert!(parse(&args(&["promote", "--socket", "/s", "/a", "relative"])).is_none());
    assert!(parse(&args(&["push", "--socket", "/s", "/a", "/b", "--undo"])).is_none());
    assert!(parse(&args(&["promote", "--socket", "/s", "/a", "/b", "--since-last"])).is_none());
}

#[test]
fn only_a_folder_left_promoted_keeps_its_store_root_alive() {
    // A promote, or a promote of a folder already promoted.
    assert!(keeps_root(false, true));
    // An undo frees it to the usual 90-day expiry, as does a folder that is not promoted.
    assert!(!keeps_root(true, false));
    assert!(!keeps_root(true, true));
    assert!(!keeps_root(false, false));
}
