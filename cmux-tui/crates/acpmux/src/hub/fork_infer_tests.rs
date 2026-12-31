//! Forks no launcher linked are stitched from their transcripts (Leo, 2026-12-12: "like we need
//! to be able to restore the other things so we see all the linked up histories and stitch it
//! together").

use super::super::Hub;
use super::super::fork_lineage::lineage;
use super::super::native_history::handle;
use super::*;
use serde_json::{Value, json};
use std::io::Write;
use std::sync::Arc;

fn home(name: &str) -> PathBuf {
    let home =
        std::env::temp_dir().join(format!("acpmux-fork-infer-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("projects/-work")).unwrap();
    home
}

fn file(home: &Path, id: &str) -> PathBuf {
    home.join(format!("projects/-work/{id}.jsonl"))
}

/// `n` turns `<label> <i>` at hour `hour`, Claude Code's compaction (its boundary, then its
/// summary) before turn `compact_at` when given.
fn turns(label: &str, n: usize, hour: u32, compact_at: Option<usize>) -> Vec<Value> {
    let mut out = Vec::new();
    for i in 0..n {
        let at = format!("2026-12-07T{hour:02}:{:02}:00.000Z", i % 60);
        if compact_at == Some(i) {
            out.push(json!({"type": "system", "subtype": "compact_boundary",
                "uuid": format!("{label}-b"), "timestamp": at, "content": "Conversation compacted"}));
            out.push(json!({"type": "user", "isCompactSummary": true, "uuid": format!("{label}-c"),
                "timestamp": at, "message": {"role": "user", "content": "This session is being continued..."}}));
        }
        out.push(json!({"type": "user", "uuid": format!("{label}-p{i}"), "timestamp": at,
            "message": {"role": "user", "content": format!("{label} {i}")}}));
        out.push(json!({"type": "assistant", "uuid": format!("{label}-a{i}"), "timestamp": at,
            "message": {"role": "assistant", "stop_reason": "end_turn",
                "content": [{"type": "text", "text": format!("answer {label} {i} {}", "x".repeat(80))}]}}));
    }
    out
}

fn write(path: &Path, lines: &[Value]) {
    let mut f = std::io::BufWriter::new(std::fs::File::create(path).unwrap());
    for line in lines {
        writeln!(f, "{line}").unwrap();
    }
}

fn link(home: &Path, name: &str, text: &str) {
    std::fs::write(home.join("projects/-work").join(name), text).unwrap();
}

/// The bytes of the first `n` lines of `id`'s transcript.
fn head_bytes(home: &Path, id: &str, n: usize) -> u64 {
    let text = std::fs::read_to_string(file(home, id)).unwrap();
    text.lines().take(n).map(|l| l.len() as u64 + 1).sum()
}

/// A large parent `kq` compacted before its turn 57, and three forks a launcher made of it, each
/// copying it from that compaction on (2 + 3 * 2 = 8 lines, 8 messages): `fa`, `fb`, then `fc`,
/// each with its own turns. Only what the launcher writes links them: `kq.forked-to` names `fc`, or
/// nothing at all (older forks).
fn fixture(home: &Path, parent_turns: usize, forked_to: bool) -> usize {
    let parent = turns("kq", parent_turns, 0, Some(parent_turns - 3));
    let copied: Vec<Value> = parent[(parent_turns - 3) * 2..].to_vec();
    assert_eq!(copied.len(), 8);
    write(&file(home, "kq"), &parent);
    for (hour, label) in [(1, "fa"), (2, "fb"), (3, "fc")] {
        std::thread::sleep(std::time::Duration::from_millis(20));
        let mut fork = copied.clone();
        fork.extend(turns(label, 2, hour, None));
        write(&file(home, label), &fork);
    }
    if forked_to {
        link(home, "kq.forked-to", "fc\n");
    }
    copied.len()
}

fn ids(chain: &[super::super::fork_lineage::Link]) -> Vec<&str> {
    chain.iter().map(|l| l.id.as_str()).collect()
}

#[test]
fn forks_never_linked_stitch_to_their_parent_newest_first() {
    for forked_to in [false, true] {
        let home = home(&format!("unlinked-{forked_to}"));
        let copied = fixture(&home, 60, forked_to);
        assert!(std::fs::metadata(file(&home, "kq")).unwrap().len() >= FORK_BOUND);
        let (floor, chain) = lineage(&file(&home, "fc"), 31);
        assert_eq!(ids(&chain), ["fb", "fa", "kq"], "forked_to {forked_to}");
        assert_eq!(floor, head_bytes(&home, "fc", copied));
        assert_eq!(chain[0].floor, head_bytes(&home, "fb", copied));
        assert_eq!(chain[1].floor, head_bytes(&home, "fa", copied));
        assert_eq!(chain[2].floor, 0);
        // An earlier fork goes back to the parent alone: a later one is not its past.
        assert_eq!(ids(&lineage(&file(&home, "fa"), 31).1), ["kq"]);
        let _ = std::fs::remove_dir_all(home);
    }
}

#[test]
fn a_fork_of_a_small_chat_is_not_a_continuation() {
    let home = home("small");
    fixture(&home, 4, false);
    assert!(std::fs::metadata(file(&home, "kq")).unwrap().len() < FORK_BOUND);
    assert_eq!(lineage(&file(&home, "fc"), 31), (0, Vec::new()));
    // The launcher named it: the one it names goes on from the parent, the others do not.
    link(&home, "kq.forked-to", "fc\n");
    let fresh = home.join("projects/-work/fresh");
    std::fs::create_dir_all(&fresh).unwrap();
    for id in ["kq", "fa", "fb", "fc", "kq.forked-to"] {
        let name = if id.contains('.') { id.to_owned() } else { format!("{id}.jsonl") };
        std::fs::copy(home.join("projects/-work").join(&name), fresh.join(&name)).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert_eq!(ids(&lineage(&fresh.join("fc.jsonl"), 31).1), ["kq"]);
    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn a_link_file_wins_over_the_transcripts() {
    let home = home("linked");
    fixture(&home, 60, false);
    // A `.forked-from` the parent does not confirm: nothing is inferred over it.
    link(&home, "fc.forked-from", "kq\n");
    assert_eq!(lineage(&file(&home, "fc"), 31), (0, Vec::new()));
    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn a_fork_of_a_fork_goes_back_through_both() {
    let home = home("nested");
    let parent = turns("kq", 60, 0, Some(57));
    let copied: Vec<Value> = parent[114..].to_vec();
    write(&file(&home, "kq"), &parent);
    std::thread::sleep(std::time::Duration::from_millis(20));
    // `f1` went on past the bound without compacting; `f2` forked it, copying it whole from
    // kq's compaction, so it holds the ends of both kq and f1.
    let mut f1 = copied.clone();
    f1.extend(turns("f1", 40, 1, None));
    write(&file(&home, "f1"), &f1);
    assert!(f1.len() > 8 && std::fs::metadata(file(&home, "f1")).unwrap().len() >= FORK_BOUND);
    std::thread::sleep(std::time::Duration::from_millis(20));
    let mut f2 = f1.clone();
    f2.extend(turns("f2", 2, 2, None));
    write(&file(&home, "f2"), &f2);
    let (floor, chain) = lineage(&file(&home, "f2"), 31);
    assert_eq!(ids(&chain), ["f1", "kq"]);
    assert_eq!(floor, head_bytes(&home, "f2", f1.len()));
    assert_eq!(chain[0].floor, head_bytes(&home, "f1", copied.len()));
    let _ = std::fs::remove_dir_all(home);
}

fn hub(home: &Path) -> Arc<Hub> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"claude": {"kind": "claude-stdio", "argv": ["claude"],
            "env": {"CLAUDE_CONFIG_DIR": home}}},
        "defaultHarness": "claude", "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = crate::store::open(&cfg.store, home).unwrap();
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat",
        "harness": "claude", "cwd": home, "status": "idle",
        "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    store.save(&meta).unwrap();
    Hub::new(cfg, store)
}

fn seeded(hub: &Hub) -> (u64, String) {
    let mut cursor = (0, String::new());
    hub.store
        .scan_kinds("chat", &["native_history"], &mut |rec| {
            cursor = (
                rec.msg["before"].as_u64().unwrap(),
                rec.msg["mark"].as_str().unwrap_or_default().to_owned(),
            );
            true
        })
        .unwrap();
    cursor
}

#[tokio::test]
async fn a_chat_on_an_unlinked_fork_scrolls_back_through_every_segment_once() {
    let home = home("stitch");
    fixture(&home, 60, false);
    let hub = hub(&home);
    {
        let session = hub.resolve("chat").unwrap();
        session.meta.lock().unwrap().set_agent_session_id(Some("fc".into()), "claude");
    }
    let session = hub.resolve("chat").unwrap();
    assert!(hub.replay_adopted(&session, "claude", file(&home, "fc")).await);
    let mut cursor = seeded(&hub);
    assert!(cursor.0 > 0, "the seed goes on into the forks");
    let mut pages = Vec::new();
    while cursor.0 > 0 {
        let reply =
            handle(&hub, &json!({"sessionId": "chat", "before": cursor.0, "mark": cursor.1}))
                .await
                .unwrap();
        cursor = (
            reply["before"].as_u64().unwrap(),
            reply["mark"].as_str().unwrap_or_default().to_owned(),
        );
        pages.push(reply);
        assert!(pages.len() < 64, "paging ends");
    }
    let mut prompts = Vec::new();
    for page in pages.iter().rev() {
        for event in page["events"].as_array().unwrap() {
            if event["kind"] == "user_message" {
                prompts.push(event["msg"]["text"].as_str().unwrap().to_owned());
            }
        }
    }
    let mut want: Vec<String> = (0..60).map(|i| format!("kq {i}")).collect();
    want.extend(["fa 0", "fa 1", "fb 0", "fb 1"].map(String::from));
    assert_eq!(prompts, want);
    let _ = std::fs::remove_dir_all(home);
}
