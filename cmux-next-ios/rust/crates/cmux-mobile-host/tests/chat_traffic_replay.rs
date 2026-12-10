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

fn replay(lines: &[(f64, String)], attached: &[String], every: Duration, deflate_from: usize, end_ms: f64) -> (Out, RowPace) {
    let base = Instant::now();
    let at = |ms: f64| base + Duration::from_micros((ms * 1000.0) as u64);
    let mut pace = RowPace::new(every);
    for chat in attached {
        pace.note_request(&json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/attach", "params": {"sessionId": chat}}).to_string());
    }
    let mut out = Out { link: 0, text: 0, messages: 0, row_waits: Vec::new(), event_wait_max: 0.0, last_rows: Default::default() };
    let mut held_since: std::collections::HashMap<String, f64> = Default::default();
    let mut send = |out: &mut Out, text: &str| {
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
    let mut flush_until = |pace: &mut RowPace, out: &mut Out, held_since: &mut std::collections::HashMap<String, f64>, until_ms: f64| {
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
        let attached: Vec<String> =
            head["attached"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_owned).collect();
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
