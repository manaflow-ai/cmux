//! What this host makes of a real acpmux stream to a phone: the fleet bench's capture
//! (cmux-tui `acpmux` `tests/mobile_link_conditions/fleet.rs`, `NETCOND_FLEET_CAPTURE`) replayed
//! through the host's row pacing (`acpmux_row_pace.rs`) and its compression (`link_deflate.rs`),
//! on the capture's own clock. One `REPLAY {json}` line per capture and policy:
//!
//! - `as_shipped`: every message, compressed from 16 KiB (the host until 2026-12-10);
//! - `deflate_1k`: every message, compressed from 1 KiB;
//! - `paced`: rows at most one per chat per 3 s, compressed from 16 KiB;
//! - `paced_deflate_1k`: both.
//!
//! `link_bytes_per_min` is what goes onto the link (payload; each message's 9-byte frame header
//! added), `rows_*` the rows sent and replaced, `row_wait_ms_*` how long a held row waited, and
//! `event_wait_ms_max` the same for everything that is not a row (always 0: nothing else waits).
//!
//! `#[ignore]`: `CHAT_REPLAY_FILES=a.ndjson,b.ndjson cargo test -p cmux-mobile-host --test
//! chat_traffic_replay -- --ignored --nocapture`.

use std::time::{Duration, Instant};

use cmux_mobile_host::acpmux_row_pace::RowPace;
use cmux_mobile_host::link_deflate;
use serde_json::{Value, json};

const FRAME_HEADER: usize = 9;

fn on_link(text: &str, deflate_from: usize) -> usize {
    let payload = if text.len() >= deflate_from {
        link_deflate::envelope(text).map_or(text.len(), |bytes| bytes.len())
    } else {
        text.len()
    };
    payload + FRAME_HEADER
}

fn is_row(text: &str) -> bool {
    text.starts_with(r#"{"jsonrpc":"2.0","method":"_acpmux/session_changed""#)
}

fn seq_of(text: &str) -> Option<(String, u64)> {
    let value = serde_json::from_str::<Value>(text).ok()?;
    let params = value.get("params")?;
    Some((params.get("sessionId")?.as_str()?.to_owned(), params.get("listSeq")?.as_u64()?))
}

struct Out {
    link: usize,
    text: usize,
    messages: usize,
    row_waits: Vec<f64>,
    event_wait_max: f64,
    last_rows: std::collections::HashMap<String, u64>,
}

fn replay(
    lines: &[(f64, String)],
    attached: &[String],
    every: Duration,
    deflate_from: usize,
    end_ms: f64,
) -> (Out, RowPace) {
    let base = Instant::now();
    let at = |ms: f64| base + Duration::from_micros((ms * 1000.0) as u64);
    let mut pace = RowPace::new(every);
    for chat in attached {
        pace.note_request(
            &json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/attach", "params": {"sessionId": chat}})
                .to_string(),
        );
    }
    let mut out = Out {
        link: 0,
        text: 0,
        messages: 0,
        row_waits: Vec::new(),
        event_wait_max: 0.0,
        last_rows: Default::default(),
    };
    let mut held_since: std::collections::HashMap<String, f64> = Default::default();
    let send = |out: &mut Out, text: &str| {
        out.link += on_link(text, deflate_from);
        out.text += text.len();
        out.messages += 1;
        if is_row(text)
            && let Some((chat, seq)) = seq_of(text)
        {
            let last = out.last_rows.entry(chat).or_default();
            assert!(seq >= *last, "a chat's rows never go backwards");
            *last = seq;
        }
    };
    let flush_until = |pace: &mut RowPace,
                       out: &mut Out,
                       held_since: &mut std::collections::HashMap<String, f64>,
                       until_ms: f64| {
        while let Some(due) = pace.due(base) {
            let due_ms = due.saturating_duration_since(base).as_secs_f64() * 1000.0;
            if due_ms > until_ms {
                break;
            }
            let texts = pace.flush(due);
            if texts.is_empty() {
                break;
            }
            for text in texts {
                if let Some((chat, _)) = seq_of(&text)
                    && let Some(since) = held_since.remove(&chat)
                {
                    out.row_waits.push(due_ms - since);
                }
                send(out, &text);
            }
        }
    };
    for (ms, text) in lines {
        flush_until(&mut pace, &mut out, &mut held_since, *ms);
        let chat = is_row(text).then(|| seq_of(text)).flatten().map(|(chat, _)| chat);
        match pace.take(text.clone(), at(*ms)) {
            Some(text) => {
                if let Some(chat) = &chat {
                    held_since.remove(chat);
                }
                send(&mut out, &text);
            }
            None => {
                assert!(is_row(text), "only a row is ever held");
                if let Some(chat) = chat {
                    held_since.entry(chat).or_insert(*ms);
                }
            }
        }
    }
    flush_until(&mut pace, &mut out, &mut held_since, end_ms + 60_000.0);
    assert_eq!(pace.due(base), None, "nothing is left held");
    (out, pace)
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    sorted.get(((sorted.len() - 1) as f64 * p).round() as usize).copied().unwrap_or(0.0)
}

#[test]
#[ignore = "a replay of a captured stream: run with CHAT_REPLAY_FILES and --ignored --nocapture"]
fn chat_traffic_replay() {
    let files = std::env::var("CHAT_REPLAY_FILES").unwrap_or_default();
    assert!(!files.is_empty(), "CHAT_REPLAY_FILES names no capture");
    for path in files.split(',') {
        let body = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{path}: {e}"));
        let mut rows = body.lines();
        let head: Value = serde_json::from_str(rows.next().expect("a header line")).expect("header");
        let attached: Vec<String> = head["attached"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect();
        let secs = head["secs"].as_f64().unwrap_or(60.0);
        let lines: Vec<(f64, String)> = rows
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .filter_map(|v| Some((v["ms"].as_f64()?, v["text"].as_str()?.to_owned())))
            .collect();
        // The last row of each chat as acpmux sent it: every policy must end on the same ones.
        let (truth, _) = replay(&lines, &attached, Duration::ZERO, usize::MAX, secs * 1000.0);
        let name = std::path::Path::new(path).file_stem().and_then(|s| s.to_str()).unwrap_or(path).to_owned();
        for (policy, every, deflate_from) in [
            ("as_shipped", Duration::ZERO, 16 << 10),
            ("deflate_1k", Duration::ZERO, 1 << 10),
            ("paced", Duration::from_millis(3000), 16 << 10),
            ("paced_deflate_1k", Duration::from_millis(3000), 1 << 10),
        ] {
            let (out, pace) = replay(&lines, &attached, every, deflate_from, secs * 1000.0);
            assert_eq!(out.last_rows, truth.last_rows, "{policy}: every chat ends on its last row");
            let mut waits = out.row_waits.clone();
            waits.sort_by(f64::total_cmp);
            let stats = pace.stats();
            let per_min = |bytes: usize| (bytes as f64 * 60.0 / secs).round();
            println!(
                "REPLAY {}",
                json!({"capture": name, "policy": policy, "messages": out.messages,
                    "text_bytes_per_min": per_min(out.text), "link_bytes_per_min": per_min(out.link),
                    "link_bytes_per_5min": per_min(out.link) * 5.0,
                    "rows_sent": stats.sent, "rows_replaced": stats.replaced,
                    "row_wait_ms_p50": percentile(&waits, 0.5), "row_wait_ms_max": waits.last().copied().unwrap_or(0.0),
                    "event_wait_ms_max": out.event_wait_max})
            );
        }
    }
}

/// A chat's list row of about 3.3 KB of text, as the rows of Aziz's Mac were on 2026-12-11 (a
/// watch's first page of 100 rows was 330 KB), from words picked by a fixed sequence so the text
/// compresses about as a real row does (his list pages went 5.3 to 1 onto the link).
fn list_row(chat: usize) -> String {
    const WORDS: [&str; 24] = [
        "the", "build", "passes", "fleet", "review", "branch", "merge", "tests", "phone", "link", "chat",
        "list", "reads", "rows", "since", "cursor", "agent", "reply", "sent", "open", "page", "bytes",
        "host", "watch",
    ];
    let mut state = chat as u64 * 2_654_435_761 + 12_345;
    let mut text = String::new();
    while text.len() < 3_000 {
        state = state.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        let word = WORDS.get((state >> 33) as usize % WORDS.len()).copied().unwrap_or("row");
        text.push_str(word);
        let hex = "0123456789abcdef".get(..((state >> 40) % 16) as usize).unwrap_or(" ");
        text.push_str(if (state >> 20).is_multiple_of(7) { hex } else { " " });
    }
    json!({"sessionId": format!("01a2{chat:04x}-392c-7c11-9f3a-5d2e8b7a{chat:04x}"), "name": format!("chat-{chat}"),
        "title": format!("Chat {chat}"), "harness": "claude", "cwd": "/Users/me/src/app", "status": "idle",
        "preview": text, "pendingPermissions": 0, "lastSeq": 4000 + chat, "updatedAt": 1_800_000_000_000_u64 - chat as u64})
    .to_string()
}

/// What one link-up costs the link in chat list replies: the whole list, as a phone read it on
/// every new channel, against the follow a phone that holds the list asks for
/// (`acpmux_list_follow.rs`). 2,900 rows: the size of the list Aziz's Mac sent (a first page of
/// 100 rows and nine pages of about 1 MB of text, 2026-12-11), with 12 rows changed and one gone
/// while the phone was away. One `REPLAY {json}` line per policy, the link bytes as this host
/// compresses a reply (from 1 KiB).
#[test]
fn a_link_up_follows_the_chat_list_instead_of_reading_it() {
    const CHATS: usize = 2_900;
    const PAGE_TEXT: usize = 1 << 20;
    let rows: Vec<String> = (0..CHATS).map(list_row).collect();
    let reply = |id: usize, body: String| format!(r#"{{"jsonrpc":"2.0","id":{id},"result":{body}}}"#);
    let page = |id: usize, rows: &[String], next: Option<usize>| {
        let cursor = next.map_or("null".to_owned(), |at| format!("\"c{at}\""));
        reply(
            id,
            format!(
                r#"{{"listEpoch":"9f3a","listSeq":812,"sessions":[{}],"nextCursor":{cursor}}}"#,
                rows.join(",")
            ),
        )
    };
    // The whole list: the watch's first 100 rows, then pages cut at 1 MiB of text.
    let mut whole = vec![("reply:watch", page(2, rows.get(..100).unwrap_or_default(), Some(100)))];
    let mut at = 100;
    while at < rows.len() {
        let (mut end, mut text) = (at, 0);
        while end < rows.len() && text + rows.get(end).map_or(0, String::len) < PAGE_TEXT {
            text += rows.get(end).map_or(0, String::len) + 1;
            end += 1;
        }
        whole.push((
            "reply:sessions",
            page(3, rows.get(at..end).unwrap_or_default(), (end < rows.len()).then_some(end)),
        ));
        at = end;
    }
    // The follow: the 12 rows that changed and the one that went.
    let changed: Vec<String> = (0..12).map(|i| list_row(i * 37)).collect();
    let follow = vec![(
        "reply:watch:follow",
        reply(
            2,
            format!(
                r#"{{"follow":true,"listEpoch":"9f3a","listSeq":840,"more":false,"gone":[{{"sessionId":"01a20999-392c"}}],"sessions":[{}]}}"#,
                changed.join(",")
            ),
        ),
    )];
    let mut link = Vec::new();
    for (policy, replies) in [("whole_list", &whole), ("follow", &follow)] {
        let text: usize = replies.iter().map(|(_, text)| text.len()).sum();
        let bytes: usize = replies.iter().map(|(_, text)| on_link(text, 1 << 10)).sum();
        let sessions = replies.iter().filter(|(kind, _)| *kind == "reply:sessions").count();
        println!(
            "REPLAY {}",
            json!({"case": "chat_list_link_up", "policy": policy, "chats": CHATS, "replies": replies.len(),
                "sessions_replies": sessions, "text_bytes": text, "link_bytes": bytes})
        );
        link.push((sessions, bytes));
    }
    let (whole, follow) =
        (link.first().copied().unwrap_or_default(), link.get(1).copied().unwrap_or_default());
    assert_eq!(whole.0, 9, "the whole list is nine `_acpmux/sessions` pages, as measured");
    assert_eq!(follow.0, 0, "a follow reads no `_acpmux/sessions` page");
    assert!(
        follow.1 * 50 < whole.1,
        "a follow of 12 rows costs {} B on the link, the whole list {} B",
        follow.1,
        whole.1
    );
}
