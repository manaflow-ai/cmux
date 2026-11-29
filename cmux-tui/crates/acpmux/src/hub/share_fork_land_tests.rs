//! A fork of someone's shared chat lands as a new chat: its records become the chat's history,
//! numbered from 1, and its provenance names whose session and which turn (RFD 0115 step 4).

use super::*;
use serde_json::json;

const SHARE: &str = "share_abcdefgh1234";
const FORK: &str = "fork_abcdefgh1234";
const CLAIM: &str = "claim_abcdefgh1234";

fn source() -> Source {
    Source {
        title: Some("Fix login".into()),
        owner_name: Some("Ana".into()),
        harness: Some("claude".into()),
        turn: Some(14),
        through_seq: Some(212),
    }
}

fn target() -> Target {
    Target {
        origin: "https://share.cmux.dev".into(),
        share_id: SHARE.into(),
        fork_id: FORK.into(),
        claim: CLAIM.into(),
    }
}

#[test]
fn provenance_names_the_owner_and_the_turn() {
    assert_eq!(provenance_line(&source()), "forked from Ana's session at turn 14");
    let no_turn = Source { turn: None, ..source() };
    assert_eq!(provenance_line(&no_turn), "forked from Ana's session");
    // A name from the bundle is one short line; none at all is "someone".
    let odd = Source { owner_name: Some("  Ana\n\u{7}Bell ".into()), ..source() };
    assert_eq!(provenance_line(&odd), "forked from Ana Bell's session at turn 14");
    let nobody = Source { owner_name: None, ..source() };
    assert_eq!(provenance_line(&nobody), "forked from someone's session at turn 14");
}

#[test]
fn provenance_record_is_a_share_fork_the_pane_reads() {
    let bundle = Bundle {
        format: FORMAT.into(),
        source: source(),
        records: vec![],
        repo: None,
        env: None,
        forked_from: Some(json!({"share_id": SHARE, "fork_id": FORK, "guest_name": "Bo"})),
    };
    let record = provenance_record(&bundle, &target());
    assert_eq!(record["from"], "share");
    assert_eq!(record["note"], "forked from Ana's session at turn 14");
    // `direct.ts` `forkedShare` reads `share.owner` and `share.turn`.
    assert_eq!(record["share"]["owner"], "Ana");
    assert_eq!(record["share"]["turn"], 14);
    assert_eq!(record["share"]["throughSeq"], 212);
    assert_eq!(record["share"]["title"], "Fix login");
    assert_eq!(record["share"]["forkId"], FORK);
    assert_eq!(record["share"]["forkedFrom"]["guest_name"], "Bo");
    // No parent here: the pane must not look one up.
    assert!(record.get("parentId").is_none());
}

#[test]
fn records_become_the_chats_history_numbered_from_one() {
    let records = vec![
        json!({"seq": 40, "at": 1000, "dir": "out", "kind": "session/prompt",
               "msg": {"method": "session/prompt", "params": {"prompt": [{"type": "text", "text": "hi"}]}}}),
        // Cut short by the relay: no payload to replay.
        json!({"seq": 41, "dir": "in", "kind": "session/update", "truncated": true, "full_bytes": 9}),
        // Not a chat record.
        json!({"seq": 42, "at": 1001, "dir": "sideways", "kind": "x", "msg": {}}),
        json!({"seq": 43, "at": 1002, "dir": "in", "kind": "", "msg": {}}),
        json!({"seq": 44, "at": 1003, "dir": "in", "kind": "session/update", "msg": "text"}),
        json!({"seq": 45, "at": 1004.5, "dir": "in", "kind": "session/update",
               "msg": {"method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk"}}}}),
        json!({"seq": 46, "at": 1005, "dir": "mux", "kind": "turn_end", "msg": {"reason": "end_turn"}}),
    ];
    let history = chat_records(&records);
    let seqs: Vec<u64> = history.iter().map(|r| r.seq).collect();
    assert_eq!(seqs, vec![1, 2, 3]);
    let kinds: Vec<&str> = history.iter().map(|r| r.kind.as_str()).collect();
    assert_eq!(kinds, vec!["session/prompt", "session/update", "turn_end"]);
    assert_eq!(history[0].at, 1000);
    assert_eq!(history[1].at, 1004);
    assert_eq!(history[2].dir, "mux");
    assert_eq!(history[0].msg, records[0]["msg"]);
    assert!(history.iter().all(|r| r.host_seq.is_none()));
}

#[test]
fn session_meta_is_a_new_chat_in_the_landed_folder() {
    let id = "0196a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b";
    let cwd = Path::new("/home/me/.acpmux/share-forks").join(id);
    let meta = session_meta(id, &source(), "codex", &cwd, 7);
    assert_eq!(meta["id"], id);
    assert_eq!(meta["harness"], "codex");
    assert_eq!(meta["cwd"], json!(cwd));
    assert_eq!(meta["title"], "Fix login");
    assert_eq!(meta["name"], "fork-2e3f4a5b");
    // Nothing of the owner's agent: it starts fresh from the transcript.
    assert!(meta.get("agentSessionId").is_none());
    // It parses as the store's own meta.
    let parsed: crate::store::SessionMeta = serde_json::from_value(meta).unwrap();
    assert_eq!(parsed.id, id);
    assert_eq!(parsed.cwd, cwd);
}

#[test]
fn the_bundle_parses_as_the_contract_writes_it() {
    let body = json!({
        "format": "cmux.share-fork.v1",
        "source": {"title": "Fix login", "owner_name": "Ana", "harness": "claude", "turn": 14, "through_seq": 212},
        "records": [{"seq": 1, "at": 1, "dir": "mux", "kind": "status", "msg": {}}],
        "repo": {"remote_url": "https://github.com/o/r.git", "head": "0123abcd", "branch": "main", "diff": ""},
        "env": {"setup": "make setup"},
        "forked_from": {"share_id": SHARE, "fork_id": FORK, "guest_id": "g", "guest_name": "Bo",
                        "through": 212, "requested_at": 0, "uploaded_at": 0}
    });
    let bundle: Bundle = serde_json::from_value(body).unwrap();
    assert_eq!(bundle.source, source());
    assert_eq!(bundle.repo.as_ref().unwrap().head.as_deref(), Some("0123abcd"));
    assert_eq!(bundle.env.as_ref().unwrap().setup.as_deref(), Some("make setup"));
    // A chat with no git folder has no `repo`.
    let bare: Bundle =
        serde_json::from_value(json!({"format": FORMAT, "source": {}, "records": []})).unwrap();
    assert!(bare.repo.is_none());
    let note = briefing(&bundle, true);
    assert!(note.starts_with(
        "this chat was forked from Ana's session at turn 14 (a claude chat \"Fix login\""
    ));
    assert!(note.contains(".git/cmux-share-fork-setup.sh and has not been run"));
    assert!(!briefing(&bundle, false).contains("setup"));
}

#[test]
fn the_guest_pages_link_names_the_fork() {
    let link = format!(
        "cmux://share-fork?origin=https%3A%2F%2Fshare.cmux.dev&share={SHARE}&fork={FORK}&claim={CLAIM}"
    );
    assert_eq!(Target::from_link(&link).unwrap(), target());
    assert_eq!(Target::from_params(&json!({"link": link})).unwrap(), target());
    let fields = json!({"origin": "https://share.cmux.dev/", "share_id": SHARE, "fork_id": FORK, "claim": CLAIM});
    assert_eq!(Target::from_params(&fields).unwrap(), target());
    assert_eq!(
        target().url(),
        format!("https://share.cmux.dev/v1/chat-shares/{SHARE}/forks/{FORK}")
    );
    let nightly = link.replacen("cmux://", "cmux-nightly://", 1);
    assert!(Target::from_link(&nightly).is_ok());
    let local = format!(
        "cmux-dev://share-fork?origin=http%3A%2F%2F127.0.0.1%3A8787&share={SHARE}&fork={FORK}&claim={CLAIM}"
    );
    assert_eq!(Target::from_link(&local).unwrap().origin, "http://127.0.0.1:8787");
}

#[test]
fn a_link_to_another_room_or_a_bad_id_is_refused() {
    let with = |origin: &str, share: &str, claim: &str| {
        format!("cmux://share-fork?origin={origin}&share={share}&fork={FORK}&claim={claim}")
    };
    for bad in [
        with("https%3A%2F%2Fevil.example", SHARE, CLAIM),
        with("http%3A%2F%2Fshare.cmux.dev", SHARE, CLAIM),
        with("http%3A%2F%2F127.0.0.1.evil.example", SHARE, CLAIM),
        with("https%3A%2F%2Fshare.cmux.dev", "../../x", CLAIM),
        with("https%3A%2F%2Fshare.cmux.dev", SHARE, "short"),
        format!("https://share-fork?origin=x&share={SHARE}&fork={FORK}&claim={CLAIM}"),
        format!("cmux://share?origin=x&share={SHARE}&fork={FORK}&claim={CLAIM}"),
        format!("cmux://share-fork?share={SHARE}&fork={FORK}&claim={CLAIM}"),
        format!("{}&claim={CLAIM}", with("https%3A%2F%2Fshare.cmux.dev", SHARE, CLAIM)),
        format!("{}&secret=x", with("https%3A%2F%2Fshare.cmux.dev", SHARE, CLAIM)),
        with("https%3A%2F%2Fshare.cmux.dev%ZZ", SHARE, CLAIM),
    ] {
        assert!(Target::from_link(&bad).is_err(), "{bad}");
    }
}

#[test]
fn only_an_https_remote_and_a_commit_are_used() {
    assert!(cloneable("https://github.com/o/r.git"));
    assert!(!cloneable("https://user:token@github.com/o/r.git"));
    assert!(!cloneable("http://github.com/o/r.git"));
    assert!(!cloneable("file:///etc"));
    assert!(!cloneable("ext::sh -c id"));
    assert!(!cloneable("https://github.com/o/r.git --upload-pack=x"));
    assert!(commit_id("0123abc"));
    assert!(commit_id(&"a".repeat(40)));
    assert!(!commit_id("main"));
    assert!(!commit_id("--orphan"));
    assert!(!commit_id("012345"));
}

#[tokio::test]
async fn a_folder_with_no_remote_is_the_diff_alone() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("fork");
    let diff = "diff --git a/hello.txt b/hello.txt\nnew file mode 100644\n--- /dev/null\n+++ b/hello.txt\n@@ -0,0 +1 @@\n+hi\n";
    let repo = Repo { diff: Some(diff.into()), ..Repo::default() };
    land_folder(&dir, Some(&repo), Some("make setup")).await.unwrap();
    assert_eq!(std::fs::read_to_string(dir.join("hello.txt")).unwrap(), "hi\n");
    assert!(dir.join(".git").is_dir());
    assert_eq!(std::fs::read_to_string(setup_path(&dir)).unwrap(), "make setup");
    // A remote that is not https is never cloned.
    let other = tmp.path().join("other");
    let bad = Repo {
        remote_url: Some("file:///etc".into()),
        head: Some("0123abc".into()),
        ..Repo::default()
    };
    assert!(land_folder(&other, Some(&bad), None).await.is_err());
}
