//! Transcript matching for `acpmux wait --match` and `--regex`.

use super::*;
use crate::rpc::Message;
use crate::transcript::Transcript;
use futures::stream::{FuturesUnordered, StreamExt};

/// What the agent produced (replies, tool output, thoughts), for --match.
/// Your own prompts are left out so a wait cannot match its own words.
fn transcript_text(t: &Transcript) -> String {
    t.items
        .iter()
        .filter(|i| !matches!(i, crate::transcript::Item::User { .. }))
        .map(crate::transcript::item_text)
        .collect::<Vec<_>>()
        .join("\n")
}

/// Resolve when a session's transcript contains the text (with `all`,
/// when every session's does). Existing text matches at once; then live
/// updates are followed.
pub(super) async fn wait_match_after_update(
    mut client: Arc<Client>,
    ids: &[(String, String)],
    matcher: &Matcher,
    timeout: Option<u64>,
    all: bool,
    notify: bool,
    json_out: bool,
) -> Result<()> {
    let started = tokio::time::Instant::now();
    let mut retried = false;
    loop {
        match wait_match_once(client.clone(), ids, matcher, all, notify, json_out).await {
            Ok(()) => return Ok(()),
            Err(error) if !retried && daemon_closed_error(&error) => {
                retried = true;
                let budget = timeout.map(|s| {
                    std::time::Duration::from_secs(s.saturating_sub(started.elapsed().as_secs()))
                });
                client = match budget {
                    Some(budget) => reconnect_after_update_with_budget(budget).await?,
                    None => reconnect_after_update().await?,
                };
            }
            Err(error) => return Err(error),
        }
    }
}

async fn wait_match_once(
    client: Arc<Client>,
    ids: &[(String, String)],
    matcher: &Matcher,
    all: bool,
    notify: bool,
    json_out: bool,
) -> Result<()> {
    let mut notes =
        client.notifications().await.ok_or_else(|| anyhow!("notifications already taken"))?;
    let mut transcripts = Vec::with_capacity(ids.len());
    let mut mesh_cursors = Vec::with_capacity(ids.len());
    for (name, id) in ids {
        // The whole history, oldest page first: a match can be old. The
        // first attach subscribes on local and direct peer routes. A mesh
        // attach returns only the page, so retain its final cursor.
        let mut t = Transcript::default();
        let mut after = 0u64;
        loop {
            let page = json!({"sessionId": id, "afterSeq": after, "limit": 5000});
            let v = client.request(method::MUX_ATTACH, page).await?;
            apply_page(&mut t, &v);
            let through = page_through(&v);
            if v["hasMore"] == true && through > after {
                after = through;
                continue;
            }
            mesh_cursors.push((v["via"] == "hub").then_some(through.max(after)));
            break;
        }
        transcripts.push((name, id, t));
    }
    let need = if all { transcripts.len() } else { 1 };
    let mut matched = vec![false; transcripts.len()];
    let mut rows: Vec<Value> = Vec::new();
    let report = |name: &str, id: &str, line: &str| {
        if !json_out {
            println!("{name:<24} matched: {line}");
        }
        if notify {
            terminal_notify(
                "acpmux",
                &format!("{name}: {}", line.chars().take(80).collect::<String>()),
            );
        }
        json!({"name": name, "sessionId": id, "matched": ["text"], "line": line})
    };
    for (i, (name, id, t)) in transcripts.iter().enumerate() {
        if rows.len() >= need {
            break;
        }
        if let Some(line) = matcher.hit(&transcript_text(t)) {
            matched[i] = true;
            rows.push(report(name, id, &line));
        }
    }
    let mut mesh_reads = FuturesUnordered::new();
    for (i, cursor) in mesh_cursors.into_iter().enumerate() {
        if !matched[i]
            && let Some(after) = cursor
        {
            mesh_reads.push(mesh_page(&client, i, transcripts[i].1, after));
        }
    }
    while rows.len() < need {
        let i = tokio::select! {
            note = notes.recv() => {
                let Some(Message::Notification { method: m, params }) = note else {
                    return Err(client.closed("following the session events"));
                };
                if m == method::MUX_DISCONNECTED {
                    return Err(client.closed("following the session events"));
                }
                let p = params.unwrap_or(Value::Null);
                let Ok(sid) = crate::cli::resolve::routed_id(&p) else { continue };
                let Some(i) = transcripts.iter().position(|(_, id, _)| id.as_str() == sid) else {
                    continue;
                };
                if matched[i] {
                    continue;
                }
                let t = &mut transcripts[i].2;
                match m.as_str() {
                    method::SESSION_UPDATE => t.apply_update(&p),
                    method::MUX_EVENT => t.apply_event(&p),
                    _ => continue,
                }
                i
            }
            Some((i, after, reply)) = mesh_reads.next() => {
                if matched[i] {
                    continue;
                }
                let reply = reply?;
                apply_page(&mut transcripts[i].2, &reply);
                let through = page_through(&reply);
                // Old holders ignore this wait parameter. They still supply any events
                // they have, but repeating an empty immediate read would busy-loop.
                if reply["waitedForEvents"] == true || through > after {
                    mesh_reads.push(mesh_page(&client, i, transcripts[i].1, through.max(after)));
                }
                i
            }
        };
        let (name, id, t) = &transcripts[i];
        if let Some(line) = matcher.hit(&transcript_text(t)) {
            matched[i] = true;
            rows.push(report(name, id, &line));
        }
    }
    if json_out {
        print_json(&json!({"sessions": rows, "timedOut": false}));
    }
    Ok(())
}

fn apply_page(transcript: &mut Transcript, reply: &Value) {
    if let Some(events) = reply.get("events").and_then(Value::as_array) {
        for event in events {
            transcript.apply_event(event);
        }
    }
}

fn page_through(reply: &Value) -> u64 {
    reply["pageThrough"]
        .as_u64()
        .or_else(|| reply["events"].as_array()?.last()?["seq"].as_u64())
        .unwrap_or(0)
}

/// A mesh attach supplies history only. Read forward from its cursor, with
/// the holder keeping the read open while the chat has no newer records.
async fn mesh_page(
    client: &Client,
    index: usize,
    id: &str,
    after: u64,
) -> (usize, u64, Result<Value>) {
    let page = json!({
        "sessionId": id, "afterSeq": after, "limit": 5000, "waitAfterSeqMs": 20_000,
    });
    (index, after, client.request(method::MUX_EVENTS, page).await)
}
