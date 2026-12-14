//! A chat moved to another of the person's machines and back is one chat, live on one machine at
//! a time, and it runs on each machine's own sign-in: no login goes with it. Leo, 2026-12-13:
//! "the session/process should be able to run anywhere, but the view of it should be able to
//! still stay on one mac", and "it's just purely about using different computers for the exact
//! same session". RFD 0074, RFD 0267; the refusal of a machine with no sign-in is
//! `hub/transfer_own_login.rs`.
use super::session_move::prompt;
use super::session_move_live::{Side, move_to_the_other};
use super::*;

/// The first machine's own login, in its harness's env. Never on the second.
const TOKEN: &str = "sk-ant-oat01-stays-on-the-first-mac";
const LOGIN: &str = "CLAUDE_CODE_OAUTH_TOKEN";

async fn side(tag: &str, peer: &str, agent_env: Value) -> Side {
    let daemon = Daemon::spawn(tag, Some(Daemon::place(peer)), agent_env).await;
    let folder = daemon.home.join("project");
    std::fs::create_dir(&folder).unwrap();
    Side { daemon, folder }
}

/// Each side's own row for the chat (`{status, movedTo}`).
async fn rows(sides: &[Side; 2], id: &str) -> Vec<Value> {
    let mut out = Vec::new();
    for side in sides {
        let mut rpc = Rpc::connect(&side.daemon.socket).await;
        let kept = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
        out.push(kept["rows"][0].clone());
    }
    out
}

/// One live chat, on side `live`; the other's row is closed and names where the chat went.
fn live_only_on(rows: &[Value], live: usize) {
    for (i, row) in rows.iter().enumerate() {
        if i == live {
            assert_ne!(row["status"], "closed", "the chat is live where it moved: {rows:?}");
        } else {
            assert_eq!(row["status"], "closed", "a move, never a fork: {rows:?}");
            assert_eq!(row["movedTo"]["host"], "target", "{rows:?}");
        }
    }
}

/// Every file under `dir` that holds `needle`.
fn files_holding(dir: &Path, needle: &[u8]) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else { return found };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            found.extend(files_holding(&path, needle));
        } else if kind.is_file()
            && std::fs::read(&path).is_ok_and(|b| b.windows(needle.len()).any(|w| w == needle))
        {
            found.push(path);
        }
    }
    found
}

/// A to B and back to A: after each move exactly one machine runs the chat and the one it left
/// keeps a closed row; on B the chat's agent runs without A's login and nothing under B's home
/// holds it; back on A it runs on A's own again.
#[tokio::test]
async fn a_chat_moved_there_and_back_is_one_chat_on_each_machines_own_login() {
    let sides =
        [side("olga", "olgb", json!({LOGIN: TOKEN})).await, side("olgb", "olga", json!({})).await];
    let mut here = Rpc::connect(&sides[0].daemon.socket).await;
    let made = here.call("session/new", json!({"cwd": sides[0].folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    here.call("session/prompt", prompt(&id, "p-seed", "seed")).await;
    let probe = format!("env: {LOGIN}");

    move_to_the_other(&sides[0], &sides[1], &id, &[]).await;
    live_only_on(&rows(&sides, &id).await, 1);
    let mut there = Rpc::connect(&sides[1].daemon.socket).await;
    there.call("session/prompt", prompt(&id, "p-there", &probe)).await;
    let said = there.texts(&id, "agent_message_chunk").await;
    assert_eq!(said.last().map(String::as_str), Some(&*format!("{LOGIN}=")), "B: {said:?}");
    assert_eq!(files_holding(&sides[1].daemon.home, TOKEN.as_bytes()), Vec::<PathBuf>::new());

    move_to_the_other(&sides[1], &sides[0], &id, &[]).await;
    live_only_on(&rows(&sides, &id).await, 0);
    assert_eq!(files_holding(&sides[1].daemon.home, TOKEN.as_bytes()), Vec::<PathBuf>::new());
    here.call("session/prompt", prompt(&id, "p-back", &probe)).await;
    let said = here.texts(&id, "agent_message_chunk").await;
    let own = format!("{LOGIN}={TOKEN}");
    assert_eq!(said.last().map(String::as_str), Some(&*own), "back on A, A's own login");
}
