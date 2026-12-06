//! Writes an acpmux home at Leo's scale for a native bench: `chats` chats of `turns` turns each,
//! through the store (`god_fixture::write_scale_home`), and prints their ids as one JSON line.
//!
//! Leo's daemon on 2026-11-18 listed 10,789 sessions under 206 workspaces. The settle matrix
//! (scripts/cmux-next/tab_switch_frames.py `--scale leo`) writes this home into the app's fresh
//! `~/.acpmux` before its first launch, then opens 205 of the chats as workspaces:
//!
//! `cargo run --release -p acpmux --example scale_home -- HOME CHATS [TURNS] [CATALOGS]`
//! `cargo run --release -p acpmux --example scale_home -- HOME --chat-rows ROWS HARNESS CWD COMMAND [ARG ...]`

use acpmux::{config, store};
use serde_json::json;
use std::{error::Error, io, path::Path, time::Instant};

fn write_long_chat(
    home: &Path,
    rows: u64,
    harness: &str,
    cwd: &str,
    argv: &[String],
) -> Result<(), Box<dyn Error>> {
    let started = Instant::now();
    let id = "01a1d001-0000-7000-8000-000000000001";
    let native_id = "00000000-0000-4000-8000-000000000001";
    let tail_marker = format!("tab-switch-fixture-end-{rows}");
    let at: u64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)?
        .as_millis()
        .try_into()?;
    let mut cfg = config::Config::default();
    cfg.store.mode = config::StoreMode::Local;
    let store = store::open(&cfg.store, home)?;
    let mut history = store
        .history_writer(id)?
        .ok_or_else(|| io::Error::other("the local store has no history writer"))?;

    // A tool call breaks the grouping of text chunks, as it does in chat_open_agent.py.
    for i in 0..rows {
        let row = i / 2;
        let (kind, update) = if i % 2 == 0 && i + 1 != rows {
            let kind = "tool_call";
            let command = format!("rg -n row{row}");
            (
                kind,
                json!({"sessionUpdate": kind, "toolCallId": format!("row-{row}"),
                "title": command, "kind": "execute", "status": "completed",
                "rawInput": {"command": command}}),
            )
        } else {
            let kind = "agent_message_chunk";
            let text = if i + 1 == rows {
                tail_marker.clone()
            } else {
                format!("Row {row}: the anchor stays put while history loads.\n\n")
            };
            (
                kind,
                json!({"sessionUpdate": kind, "content": {"type": "text",
                "text": text}}),
            )
        };
        history.write(&store::EventRecord {
            seq: i + 1,
            at,
            dir: "in".into(),
            kind: kind.into(),
            msg: json!({"jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": native_id, "update": update}}),
            host_seq: None,
        })?;
    }
    history.commit()?;
    let meta = serde_json::from_value(json!({
        "schema": store::META_SCHEMA, "id": id, "name": "tab-switch-long-chat",
        "harness": harness, "harnessArgv": argv, "cwd": cwd, "agentSessionId": native_id,
        "status": "idle", "createdAt": at, "updatedAt": at, "lastSeq": rows,
        "transcriptSeq": rows, "eventCount": rows,
        "agentCapabilities": {"loadSession": true}
    }))?;
    store.save(&meta)?;
    store.flush()?;
    println!(
        "{}",
        json!({"session": id, "rows": rows, "last_seq": rows, "tail_marker": tail_marker,
        "ms": started.elapsed().as_millis() as u64})
    );
    Ok(())
}

fn long_chat_args(home: &Path, args: &[String]) -> Result<(), Box<dyn Error>> {
    let [rows, harness, cwd, command, argv @ ..] = args else {
        return Err("usage: scale_home HOME --chat-rows ROWS HARNESS CWD COMMAND [ARG ...]".into());
    };
    let rows = rows.parse()?;
    if rows == 0 {
        return Err("chat row count must be positive".into());
    }
    let argv = [std::slice::from_ref(command), argv].concat();
    write_long_chat(home, rows, harness, cwd, &argv)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let usage = "usage: scale_home HOME CHATS [TURNS] [CATALOGS]";
    let home = std::path::PathBuf::from(args.first().expect(usage));
    if let [_, mode, tail @ ..] = args.as_slice() {
        if mode == "--chat-rows" {
            if let Err(error) = long_chat_args(&home, tail) {
                eprintln!("scale_home {}: {error}", home.display());
                std::process::exit(1);
            }
            return;
        }
    }
    let number = |index: usize, default: usize| {
        args.get(index)
            .map(|v| v.parse::<usize>().expect(usage))
            .unwrap_or(default)
    };
    let (chats, turns, catalogs) = (number(1, 10_789), number(2, 1), number(3, 4));
    let started = std::time::Instant::now();
    let ids = acpmux::god_fixture::write_scale_home(&home, chats, turns, catalogs)
        .unwrap_or_else(|error| panic!("scale_home {}: {error}", home.display()));
    println!(
        "{}",
        serde_json::json!({"home": home, "chats": ids.len(), "turns": turns,
            "ms": started.elapsed().as_millis() as u64, "ids": ids})
    );
}
