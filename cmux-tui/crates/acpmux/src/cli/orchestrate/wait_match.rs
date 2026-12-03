//! Transcript matching for `acpmux wait --match` and `--regex`.

use super::*;
use crate::rpc::Message;
use crate::transcript::Transcript;
use futures::stream::{FuturesUnordered, StreamExt};
use std::time::Duration;

// Compatibility reads against daemons that return a snapshot for every request.
const LEGACY_READ_INTERVAL: Duration = Duration::from_millis(500);

struct SessionMatch<'a> {
    name: &'a str,
    id: &'a str,
    transcript: Transcript,
    mesh_after: Option<u64>,
    matched: bool,
}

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
    for (name, id) in ids {
        // The whole history, oldest page first: a match can be old. The
        // first attach subscribes on local and direct peer routes. A mesh
        // attach returns only the page, so retain its final cursor.
        let mut t = Transcript::default();
        let mut after = 0u64;
        let mesh_after = loop {
            let page = json!({"sessionId": id, "afterSeq": after, "limit": 5000});
            let v = client.request(method::MUX_ATTACH, page).await?;
            apply_page(&mut t, &v);
            let through = page_through(&v);
            if v.get("hasMore").and_then(Value::as_bool) == Some(true) && through > after {
                after = through;
                continue;
            }
            break (v.get("via").and_then(Value::as_str) == Some("hub"))
                .then_some(through.max(after));
        };
        transcripts.push(SessionMatch { name, id, transcript: t, mesh_after, matched: false });
    }
    let need = if all { transcripts.len() } else { 1 };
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
    let mut mesh_reads = FuturesUnordered::new();
    for (i, session) in transcripts.iter_mut().enumerate() {
        if rows.len() >= need {
            break;
        }
        if let Some(line) = matcher.hit(&transcript_text(&session.transcript)) {
            session.matched = true;
            rows.push(report(session.name, session.id, &line));
        } else if let Some(after) = session.mesh_after {
            mesh_reads.push(mesh_page(&client, i, session.id, after, false));
        }
    }
    while rows.len() < need {
        let session = tokio::select! {
            note = notes.recv() => {
                let Some(Message::Notification { method: m, params }) = note else {
                    return Err(client.closed("following the session events"));
                };
                if m == method::MUX_DISCONNECTED {
                    return Err(client.closed("following the session events"));
                }
                let p = params.unwrap_or(Value::Null);
                let Ok(sid) = crate::cli::resolve::routed_id(&p) else { continue };
                let Some(session) = transcripts.iter_mut().find(|session| session.id == sid) else {
                    continue;
                };
                if session.matched {
                    continue;
                }
                match m.as_str() {
                    method::SESSION_UPDATE => session.transcript.apply_update(&p),
                    method::MUX_EVENT => session.transcript.apply_event(&p),
                    _ => continue,
                }
                session
            }
            Some((i, after, reply)) = mesh_reads.next() => {
                let Some(session) = transcripts.get_mut(i) else { continue };
                if session.matched {
                    continue;
                }
                let reply = reply?;
                let through = page_through(&reply);
                // A daemon that did not hold an empty read needs a paced retry.
                let pace_legacy = through <= after
                    && reply.get("waitedForEvents").and_then(Value::as_bool) != Some(true);
                mesh_reads.push(mesh_page(&client, i, session.id, through.max(after), pace_legacy));
                if !apply_page(&mut session.transcript, &reply) {
                    continue;
                }
                session
            }
        };
        if let Some(line) = matcher.hit(&transcript_text(&session.transcript)) {
            session.matched = true;
            rows.push(report(session.name, session.id, &line));
        }
    }
    if json_out {
        print_json(&json!({"sessions": rows, "timedOut": false}));
    }
    Ok(())
}

fn apply_page(transcript: &mut Transcript, reply: &Value) -> bool {
    let Some(events) = reply.get("events").and_then(Value::as_array) else { return false };
    for event in events {
        transcript.apply_event(event);
    }
    !events.is_empty()
}

fn page_through(reply: &Value) -> u64 {
    reply
        .get("pageThrough")
        .and_then(Value::as_u64)
        .or_else(|| reply.get("events")?.as_array()?.last()?.get("seq")?.as_u64())
        .unwrap_or(0)
}

/// A mesh attach supplies history only. Read forward from its cursor, with
/// the holder keeping the read open while the chat has no newer records.
async fn mesh_page(
    client: &Client,
    index: usize,
    id: &str,
    after: u64,
    pace_legacy: bool,
) -> (usize, u64, Result<Value>) {
    if pace_legacy {
        tokio::time::sleep(LEGACY_READ_INTERVAL).await;
    }
    let page = json!({
        "sessionId": id, "afterSeq": after, "limit": 5000, "waitAfterSeqMs": 20_000,
    });
    (index, after, client.request(method::MUX_EVENTS, page).await)
}
