//! A chat on a forked transcript pages back through the fork's earlier siblings and its
//! parent, each copied message once (Leo, 2026-12-12: "but i want a stitched one i want to see it
//! all here").

use super::super::Hub;
use super::super::native_history::handle;
use super::*;
use serde_json::{Value, json};
use std::io::Write;
use std::sync::Arc;

fn home(name: &str) -> PathBuf {
    let home =
        std::env::temp_dir().join(format!("acpmux-fork-lineage-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("projects/-work")).unwrap();
    home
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

fn file(home: &Path, id: &str) -> PathBuf {
    home.join(format!("projects/-work/{id}.jsonl"))
}

/// The lines of `turns` turns named `<label> <n>` (a prompt and an answer, each with a uuid), at
/// hour `hour`; a compaction summary before turn `compact_at`, when given.
fn turns(label: &str, n: usize, hour: u32, compact_at: Option<usize>) -> Vec<Value> {
    let mut out = Vec::new();
    for i in 0..n {
        let at = format!("2026-12-07T{hour:02}:{:02}:00.000Z", i % 60);
        if compact_at == Some(i) {
            out.push(json!({"type": "user", "isCompactSummary": true, "uuid": format!("{label}-c"),
                "timestamp": at, "message": {"role": "user", "content": "This session is being continued..."}}));
        }
        out.push(json!({"type": "user", "uuid": format!("{label}-p{i}"), "timestamp": at,
            "message": {"role": "user", "content": format!("{label} {i}")}}));
        out.push(json!({"type": "assistant", "uuid": format!("{label}-a{i}"), "timestamp": at,
            "message": {"role": "assistant", "stop_reason": "end_turn",
                "content": [{"type": "text", "text": format!("answer {label} {i}")}]}}));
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

/// A parent compacted before its turn 3; an earlier fork `fa` and the current
/// fork `fc` both copied the parent from that compaction on and went on with their own turns.
fn fixture(home: &Path) {
    let parent = turns("kq", 5, 0, Some(3));
    let copied: Vec<Value> = parent[6..].to_vec(); // the summary, then kq 3 and kq 4
    assert_eq!(copied.len(), 5);
    write(&file(home, "kq"), &parent);
    let mut fa = copied.clone();
    fa.extend(turns("fa", 3, 1, None));
    write(&file(home, "fa"), &fa);
    let mut fc = copied;
    fc.extend(turns("fc", 3, 2, None));
    write(&file(home, "fc"), &fc);
    link(home, "fa.forked-from", "kq\n");
    link(home, "fc.forked-from", "kq\n");
    link(home, "kq.forks", "{\"id\":\"fa\",\"copied\":5}\n{\"id\":\"fc\",\"copied\":5}\n");
    link(home, "kq.forked-to", "fc\n");
}

/// Every native page from `cursor` back, newest first.
async fn page_all(hub: &Arc<Hub>, mut cursor: (u64, String)) -> Vec<Value> {
    let mut pages = Vec::new();
    while cursor.0 > 0 {
        let reply =
            handle(hub, &json!({"sessionId": "chat", "before": cursor.0, "mark": cursor.1}))
                .await
                .unwrap();
        cursor = (
            reply["before"].as_u64().unwrap(),
            reply["mark"].as_str().unwrap_or_default().to_owned(),
        );
        pages.push(reply);
        assert!(pages.len() < 64, "paging ends");
    }
    pages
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

/// Prompts as their text and dividers as `--- text`, oldest first.
fn rows(pages: &[Value]) -> Vec<String> {
    let mut rows = Vec::new();
    for page in pages.iter().rev() {
        for event in page["events"].as_array().unwrap() {
            match event["kind"].as_str().unwrap() {
                "user_message" => rows.push(event["msg"]["text"].as_str().unwrap().to_owned()),
                "host_notice" => {
                    rows.push(format!("--- {}", event["msg"]["text"].as_str().unwrap()))
                }
                _ => {}
            }
        }
    }
    rows
}

fn logged_prompts(hub: &Hub) -> Vec<String> {
    let mut out = Vec::new();
    hub.store
        .scan_kinds("chat", &["user_message"], &mut |rec| {
            out.push(rec.msg["text"].as_str().unwrap_or_default().to_owned());
            true
        })
        .unwrap();
    out
}

#[test]
fn the_lineage_is_the_earlier_sibling_then_the_parent() {
    let home = home("order");
    fixture(&home);
    let (floor, chain) = lineage(&file(&home, "fc"), 31);
    let ids: Vec<&str> = chain.iter().map(|l| l.id.as_str()).collect();
    assert_eq!(ids, ["fa", "kq"]);
    let copied_bytes = |id: &str| {
        let text = std::fs::read_to_string(file(&home, id)).unwrap();
        text.lines().take(5).map(|l| l.len() as u64 + 1).sum::<u64>()
    };
    assert_eq!(floor, copied_bytes("fc"));
    assert_eq!(chain[0].floor, copied_bytes("fa"));
    assert_eq!(chain[1].floor, 0);
    // The earlier fork has no earlier sibling; its chain is the parent alone.
    let (_, chain) = lineage(&file(&home, "fa"), 31);
    assert_eq!(chain.iter().map(|l| l.id.as_str()).collect::<Vec<_>>(), ["kq"]);
    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn a_link_the_parent_does_not_confirm_is_not_followed() {
    let home = home("unconfirmed");
    fixture(&home);
    link(&home, "kq.forks", "{\"id\":\"fa\",\"copied\":5}\n");
    assert_eq!(lineage(&file(&home, "fc"), 31), (0, Vec::new()));
    // A symlinked link file is never read.
    link(&home, "kq.forks", "{\"id\":\"fa\",\"copied\":5}\n{\"id\":\"fc\",\"copied\":5}\n");
    let from = home.join("projects/-work/fc.forked-from");
    std::fs::remove_file(&from).unwrap();
    link(&home, "elsewhere", "kq\n");
    #[cfg(unix)]
    std::os::unix::fs::symlink(home.join("projects/-work/elsewhere"), &from).unwrap();
    assert_eq!(lineage(&file(&home, "fc"), 31).1, Vec::new());
    let _ = std::fs::remove_dir_all(home);
}

#[tokio::test]
async fn a_forked_chat_scrolls_back_through_its_whole_lineage_once() {
    let home = home("stitch");
    fixture(&home);
    let hub = hub(&home);
    {
        let session = hub.resolve("chat").unwrap();
        session.meta.lock().unwrap().set_agent_session_id(Some("fc".into()), "claude");
    }
    let session = hub.resolve("chat").unwrap();
    assert!(hub.replay_adopted(&session, "claude", file(&home, "fc")).await);
    // The seeded log is the fork's own work: what it copied shows from the parent.
    assert_eq!(logged_prompts(&hub), ["fc 0", "fc 1", "fc 2"]);
    let seed = seeded(&hub);
    assert!(seed.0 > 0, "the seed goes on into the lineage");
    let pages = page_all(&hub, seed).await;
    let got = rows(&pages);
    let prompts: Vec<&str> =
        got.iter().map(String::as_str).filter(|r| !r.starts_with("--- ")).collect();
    assert_eq!(prompts, ["kq 0", "kq 1", "kq 2", "kq 3", "kq 4", "fa 0", "fa 1", "fa 2"]);
    let at = |row: &str| got.iter().position(|r| r == row).unwrap();
    assert_eq!(got[at("kq 3") - 1], "--- compacted");
    assert!(got[at("kq 4") + 1].starts_with("--- resumed"), "{got:?}");
    assert!(got.last().unwrap().starts_with("--- resumed"), "{got:?}");
    let hops: Vec<&Value> = pages.iter().filter_map(|p| p.get("olderTranscript")).collect();
    assert_eq!(
        hops.iter().map(|h| h["agentSessionId"].as_str().unwrap()).collect::<Vec<_>>(),
        ["fa", "kq"]
    );
    let _ = std::fs::remove_dir_all(home);
}

#[tokio::test]
async fn a_forked_chat_with_a_recorded_parent_still_shows_earlier_forks() {
    let home = home("recorded-parent");
    fixture(&home);
    let hub = hub(&home);
    let session = hub.resolve("chat").unwrap();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.set_agent_session_id(Some("kq".into()), "claude");
        meta.set_agent_session_id(Some("fc".into()), "claude");
    }
    assert!(hub.replay_adopted(&session, "claude", file(&home, "fc")).await);
    assert_eq!(logged_prompts(&hub), ["fc 0", "fc 1", "fc 2"]);

    let history = rows(&page_all(&hub, seeded(&hub)).await);
    let prompts: Vec<&str> =
        history.iter().map(String::as_str).filter(|row| !row.starts_with("--- ")).collect();
    assert_eq!(prompts, ["kq 0", "kq 1", "kq 2", "kq 3", "kq 4", "fa 0", "fa 1", "fa 2"]);
    let _ = std::fs::remove_dir_all(home);
}
