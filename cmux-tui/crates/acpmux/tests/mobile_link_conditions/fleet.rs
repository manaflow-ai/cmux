//! What a phone that shows no chat is sent by a Mac whose chats are busy (the fleet bench).
//!
//! On 2026-12-10 a Mac with about 900 chats sent its phone 50 to 170 KB/s of `chat` traffic,
//! minute after minute, while the phone sat on its Workspaces screen (the mobile host's traffic
//! lines; 1.17 MB/s in a minute with reconnects). The chats' own journals grew by about 1.6 KB/s
//! in those minutes, so the stream was not transcript text. This bench says what it was: a hub
//! holding `NETCOND_FLEET_ROWS` idle chats and `NETCOND_FLEET_BUSY` chats whose agents stream
//! (half text every `NETCOND_FLEET_PACE_MS`, half tool calls), and one phone per variant, each on
//! its own shaped link (`NETCOND_FLEET_PROFILE`, default lte), all reading at once for
//! `NETCOND_FLEET_SECS`:
//!
//! - `today`: the app's requests as they are (`initialize` with no `_meta`, the watch on);
//! - `lean`: `omitTimeBreakdown`;
//! - `delta`: `omitTimeBreakdown`, `sessionChangedDelta` and `chunkDeltas`;
//! - `paused`: the watch off (what the web pane does on a hidden page);
//! - each of them with `+open`: one busy chat attached, as a chat left open on the phone is.
//!
//! One `NETCOND` line per value (`phase` `fleet_idle`, `scale` the variant): bytes a minute as
//! JSON text and as the phone's link carries them (the host deflates from 16 KiB), per message
//! type (`down:<type>`), per row kind (`row:<kind>`), the busiest chat's share, the breakdown's
//! bytes, and `reopen_*`: what one reconnect costs (`initialize`, the watch's first page and the
//! open chat's attach from its cursor).
//!
//! `NETCOND_FLEET_CAPTURE=DIR` writes what the `today` phones were sent to `DIR/<variant>.ndjson`
//! (a first line naming the attached chat, then `{"ms", "text"}` per notification), for the Mac
//! host's replay (cmux-next-ios `cmux-mobile-host` `tests/chat_traffic_replay.rs`), which says
//! what the host's own pacing and compression make of the same stream.
//!
//! `#[ignore]`: `cargo test -p acpmux --test mobile_link_conditions fleet -- --ignored --nocapture`.

use super::*;
use std::collections::BTreeMap;

struct Variant {
    name: &'static str,
    meta: Value,
    watch: Value,
}

fn variants() -> Vec<Variant> {
    let on = json!({"enabled": true, "limit": WATCH_LIMIT});
    let delta =
        json!({"omitTimeBreakdown": true, "sessionChangedDelta": true, "chunkDeltas": true});
    vec![
        Variant { name: "today", meta: json!({}), watch: on.clone() },
        Variant { name: "lean", meta: json!({"omitTimeBreakdown": true}), watch: on.clone() },
        Variant { name: "delta", meta: delta.clone(), watch: on },
        Variant { name: "paused", meta: delta, watch: json!({"enabled": false}) },
    ]
}

/// The phone's open with `meta` in its `initialize` and `watch` as its watch.
async fn open(
    addr: std::net::SocketAddr,
    token: &str,
    meta: &Value,
    watch: &Value,
    deadline: Instant,
) -> Result<Link, String> {
    let mut meta = meta.clone();
    meta["localAppToken"] = json!(token);
    let mut link = tokio::time::timeout_at(deadline, Link::dial(addr))
        .await
        .map_err(|_| "connect timed out".to_owned())??;
    let init = link
        .post(
            "initialize",
            json!({"protocolVersion": 1, "clientInfo": {"name": "cmux-ios", "version": "1"},
                   "clientCapabilities": {}, "_meta": {"acpmux": meta}}),
        )
        .await?;
    let watched = link.post("_acpmux/watch", watch.clone()).await?;
    let (_, init) = link.answer(init, deadline).await?;
    link.capabilities = init
        .pointer("/_meta/acpmux/capabilities")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    link.answer(watched, deadline).await?;
    Ok(link)
}

/// What one phone was sent in its window, and by one reconnect after it.
struct Seen {
    name: String,
    secs: f64,
    notices: Vec<Notice>,
    down: BTreeMap<String, (u64, u64)>,
    link_down: u64,
    wire_down: u64,
    reopen_text: u64,
    reopen_link: u64,
    reopen_ms: f64,
    first_chunk_ms: Option<f64>,
    chunk_gaps_ms: Vec<f64>,
}

#[allow(clippy::too_many_arguments)]
async fn phone(
    name: String,
    upstream: std::net::SocketAddr,
    token: String,
    profile: LinkProfile,
    meta: Value,
    watch: Value,
    open_chat: Option<String>,
    window: Duration,
    seed: u64,
) -> Result<Seen, String> {
    let trace = Trace::new();
    let (shaper, _hop) = Shaper::start_through(upstream, profile, None, seed, &trace)
        .await
        .map_err(|e| e.to_string())?;
    let deadline = Instant::now() + BOUND;
    let mut link = open(shaper.addr(), &token, &meta, &watch, deadline).await?;
    let mut cursor = None;
    if let Some(chat) = &open_chat {
        let (_, reply) = link.attach(chat, None, deadline).await?;
        cursor = rows(&reply).into_iter().max();
    }
    // What the open leaves behind (rows of the first changes, the attach's follow-ups).
    link.drain(Instant::now() + Duration::from_secs(3)).await;
    let _ = window_of(&shaper, &link);
    let capture = std::env::var("NETCOND_FLEET_CAPTURE").ok().filter(|_| name.starts_with("today"));
    {
        let mut tap = link.tap.inner.lock().unwrap();
        tap.detail = true;
        tap.capture = capture.is_some();
    }
    let began = Instant::now();
    link.drain(began + window).await;
    let secs = began.elapsed().as_secs_f64();
    let (t, wire) = window_of(&shaper, &link);
    // The open chat's stream as the person sees it: the gaps between its text chunks.
    let chunks: Vec<Instant> = t
        .notices
        .iter()
        .filter(|n| n.key.ends_with("/agent_message_chunk") || n.key == method::MUX_CHUNK)
        .map(|n| n.at)
        .collect();
    let chunk_gaps_ms = chunks.windows(2).map(|w| ms(w[1] - w[0])).collect();
    let first_chunk_ms = chunks.first().map(|at| ms(*at - began));
    if let Some(dir) = capture {
        let mut out =
            json!({"attached": open_chat.iter().collect::<Vec<_>>(), "secs": secs}).to_string();
        out.push('\n');
        for n in &t.notices {
            if let Some(body) = &n.body {
                out.push_str(&json!({"ms": ms(n.at - began), "text": body}).to_string());
                out.push('\n');
            }
        }
        let _ = std::fs::create_dir_all(&dir);
        let path = Path::new(&dir).join(format!("{}.ndjson", name.replace('+', "-")));
        std::fs::write(&path, out).map_err(|e| format!("capture {}: {e}", path.display()))?;
    }
    drop(link);
    // One reconnect: the link came back, the app binds a new channel.
    let again = Instant::now();
    let deadline = again + BOUND;
    let mut link = open(shaper.addr(), &token, &meta, &watch, deadline).await?;
    if let Some(chat) = &open_chat {
        link.attach(chat, cursor, deadline).await?;
    }
    let reopen_ms = ms(again.elapsed());
    let (r, _) = window_of(&shaper, &link);
    let reopen_text = r.down.values().map(|v| v.1).sum();
    Ok(Seen {
        name,
        secs,
        notices: t.notices,
        down: t.down,
        link_down: t.link_down,
        wire_down: wire.1,
        reopen_text,
        reopen_link: r.link_down,
        reopen_ms,
        first_chunk_ms,
        chunk_gaps_ms,
    })
}

fn window_of(shaper: &Shaper, link: &Link) -> (TapInner, (u64, u64)) {
    let c = shaper.counters();
    shaper.reset_counters();
    (link.tap.take(), (c.up_bytes, c.down_bytes))
}

fn percentile(sorted: &[f64], p: f64) -> Option<f64> {
    if sorted.is_empty() {
        return None;
    }
    let at = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted.get(at).copied()
}

fn report(profile: &str, seen: &Seen) {
    let k = Key { profile, phase: "fleet_idle", scale: &seen.name, run: 0, seed: 0 };
    let per_min = |b: u64| Some((b as f64 * 60.0 / seen.secs).round());
    let text: u64 = seen.down.values().map(|v| v.1).sum();
    emit(&k, "text_bytes_per_min_down", per_min(text));
    emit(&k, "link_bytes_per_min_down", per_min(seen.link_down));
    emit(&k, "wire_bytes_per_min_down", per_min(seen.wire_down));
    emit(&k, "link_bytes_per_5min_down", Some((seen.link_down as f64 * 300.0 / seen.secs).round()));
    for (name, (n, bytes)) in &seen.down {
        emit(&k, &format!("down:{name}"), per_min(*bytes));
        emit(&k, &format!("msgs_down:{name}"), per_min(*n));
    }
    let mut kinds: BTreeMap<&str, (u64, u64)> = BTreeMap::new();
    let mut chats: BTreeMap<&str, u64> = BTreeMap::new();
    let mut breakdown = 0;
    for n in &seen.notices {
        if n.key == method::MUX_SESSION_CHANGED || n.key == "_acpmux/session_patch" {
            let slot = kinds.entry(n.kind.as_str()).or_default();
            slot.0 += 1;
            slot.1 += n.text;
            breakdown += n.breakdown;
        }
        *chats.entry(n.session.as_str()).or_default() += n.text;
    }
    for (kind, (n, bytes)) in &kinds {
        emit(&k, &format!("row:{kind}"), per_min(*bytes));
        emit(&k, &format!("msgs_row:{kind}"), per_min(*n));
    }
    emit(&k, "time_breakdown_bytes_per_min", per_min(breakdown));
    emit(&k, "chats_heard", Some(chats.len() as f64));
    let busiest = chats.values().copied().max().unwrap_or(0);
    emit(&k, "busiest_chat_bytes_per_min", per_min(busiest));
    emit(&k, "reopen_text_bytes", Some(seen.reopen_text as f64));
    emit(&k, "reopen_link_bytes", Some(seen.reopen_link as f64));
    emit(&k, "reopen_ms", Some(seen.reopen_ms));
    if seen.name.ends_with("+open") {
        let mut gaps = seen.chunk_gaps_ms.clone();
        gaps.sort_by(f64::total_cmp);
        emit(&k, "open_chat_first_chunk_ms", seen.first_chunk_ms);
        emit(&k, "open_chat_chunks", Some((gaps.len() + 1) as f64));
        emit(&k, "open_chat_chunk_gap_p50_ms", percentile(&gaps, 0.5));
        emit(&k, "open_chat_chunk_gap_p95_ms", percentile(&gaps, 0.95));
        emit(&k, "open_chat_chunk_gap_max_ms", gaps.last().copied());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
#[ignore = "the fleet bench: run with --ignored --nocapture"]
async fn fleet_chat_bytes_to_a_phone_that_shows_no_chat() {
    let scratch = daemon_env::Scratch::new("netcond-fleet");
    let idle = env_u64("NETCOND_LIST_ROWS", 900) as usize;
    let busy = env_u64("NETCOND_FLEET_BUSY", 8);
    let secs = env_u64("NETCOND_FLEET_SECS", 60);
    let turns = env_u64("NETCOND_FLEET_TURNS", 40);
    let pace = env_u64("NETCOND_FLEET_PACE_MS", 50);
    let hub = list_hub(&scratch.path().join("home"), idle);
    let listener = app_ws::listen(&hub).await;
    let upstream: std::net::SocketAddr =
        listener.url.trim_start_matches("ws://").trim_end_matches('/').parse().unwrap();
    let file = ProfileFile::builtin();
    let profile_name = std::env::var("NETCOND_FLEET_PROFILE").unwrap_or_else(|_| "lte".to_owned());
    let profile =
        file.get(&profile_name).unwrap_or_else(|| panic!("no profile {profile_name}")).clone();
    let cwd = scratch.path().join("work");
    std::fs::create_dir_all(&cwd).unwrap();

    // The busy chats, each with some history (a row's size grows with its turns), then a driver
    // that keeps its agent working: even ones stream text, odd ones call tools.
    let mut control = Control::new(&hub);
    let mut chats = Vec::new();
    for i in 0..busy {
        let made = control
            .call(
                method::SESSION_NEW,
                json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"name": format!("busy {i}")}}}),
            )
            .await;
        let id =
            made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}")).to_owned();
        control.seed(&id, 0, turns).await;
        chats.push(id);
    }
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut drivers = Vec::new();
    for (i, chat) in chats.iter().cloned().enumerate() {
        let (hub, stop) = (hub.clone(), stop.clone());
        drivers.push(tokio::spawn(async move {
            let mut control = Control::new(&hub);
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                let text = if i % 2 == 0 {
                    format!("ticking:{}:{pace}", 10_000 / pace.max(1))
                } else {
                    "works-through-cancel".to_owned()
                };
                let turn = control.prompt(&chat, &text).await;
                let _ = control.answer(turn, BOUND).await;
            }
        }));
    }
    tokio::time::sleep(Duration::from_secs(2)).await;

    let window = Duration::from_secs(secs);
    let only = env_list("NETCOND_FLEET_PHONES", &[]);
    let mut phones = Vec::new();
    for (n, v) in variants().into_iter().enumerate() {
        for open_chat in [None, chats.first().cloned()] {
            let name =
                if open_chat.is_some() { format!("{}+open", v.name) } else { v.name.to_owned() };
            if !only.is_empty() && !only.contains(&name) {
                continue;
            }
            phones.push(tokio::spawn(phone(
                name,
                upstream,
                listener.token.clone(),
                profile.clone(),
                v.meta.clone(),
                v.watch.clone(),
                open_chat,
                window,
                n as u64,
            )));
        }
    }
    let label = profile.label(None);
    let mut bad = Vec::new();
    for task in phones {
        match task.await.unwrap() {
            Ok(seen) => report(&label, &seen),
            Err(why) => bad.push(why),
        }
    }
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    for driver in drivers {
        driver.abort();
    }
    println!(
        "NETCOND-FLEET {}",
        json!({"idle": idle, "busy": busy, "secs": secs, "seeded_turns": turns, "pace_ms": pace,
               "profile": label})
    );
    assert!(bad.is_empty(), "{bad:#?}");
}
