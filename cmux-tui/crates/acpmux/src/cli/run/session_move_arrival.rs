//! Post-commit arrival wait for moved chats (`settle_arrivals`, `await_arrival_with_schedule`).

use super::*;

/// How long a move waits, after its commit, for this machine to list the chat reachable on the
/// target (`await_arrival_with_schedule`), and how often it asks. The row is there within a poll
/// or two of the commit while the link is up; the bound is for a link on its way back (connecting,
/// reconnecting, degraded). A link that is offline (never reached and its attempts failed,
/// removed, or its token refused) or idle (no link open, and the wait's own reads are lists,
/// which never dial one, `peer_demand_wait.rs`) ends the wait at once (`link_gone`): no row
/// comes from it within the bound, and waiting it out cost every such move the whole 5 s.
// timeout: post-commit arrival visibility bound; offline links return immediately
const ARRIVAL_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
/// Fast-ramp poll schedule for `await_arrival_with_schedule`: checks immediately first, then
/// ramps quickly (5ms -> 10ms -> 25ms -> 50ms) so fast peer notifications exit in milliseconds.
const ARRIVAL_POLL_RAMP: &[std::time::Duration] = &[
    // timeout: arrival poll ramp step for fast move-exit detection
    std::time::Duration::from_millis(5),
    // timeout: arrival poll ramp step for fast move-exit detection
    std::time::Duration::from_millis(10),
    // timeout: arrival poll ramp step for fast move-exit detection
    std::time::Duration::from_millis(25),
    // timeout: steady-state arrival poll interval
    std::time::Duration::from_millis(50),
];

fn arrival_poll_step(schedule: &[std::time::Duration], attempt: usize) -> std::time::Duration {
    schedule
        .get(attempt)
        .or_else(|| schedule.last())
        .copied()
        // timeout: fallback arrival poll interval when schedule is empty
        .unwrap_or(std::time::Duration::from_millis(50))
}

/// The key this machine lists the moved chat `there` under once it runs on `target`
/// (`Hub::rows_by_key`): `TARGET/ID`, the peer's mirrored row, or the bare id when the target
/// is this machine (`--from` a peer to here). Never the bare id for a peer: a move keeps the
/// chat's id, so that names the closed row the source keeps, which no wait turns into a peer's.
pub(super) fn arrival_key(target: &Target, there: &str) -> String {
    if target.ssh.is_empty() { there.to_owned() } else { format!("{}/{there}", target.name) }
}

/// Whether `reply` (`_acpmux/info` with `sessionIds`, `row: true`) lists the moved chat `id` as
/// a reachable row of a peer: a peer's row, not a last-known copy (`stale`), its link up
/// (`peerState` connected or degraded, as `ls` reads it, `cli/ls_table.rs`). `Err`: why not yet.
pub(super) fn arrived(reply: &Value, id: &str) -> Result<(), String> {
    let rows = reply.get("rows").and_then(Value::as_array).into_iter().flatten();
    let mut why = "not listed here yet".to_owned();
    for row in rows
        .filter(|r| r.is_object())
        .filter(|r| r.get("sessionId").and_then(Value::as_str).is_none_or(|s| s == id))
    {
        let state = row.get("peerState").and_then(Value::as_str);
        if row.get("peer").and_then(Value::as_str).is_none_or(str::is_empty) {
            if row.get("status").and_then(Value::as_str) != Some("closed") {
                return Ok(());
            }
            why = "listed here as closed".to_owned();
        } else if row.get("stale").and_then(Value::as_bool) == Some(true) {
            why = format!("listed as its last-known copy (peer {})", state.unwrap_or("down"));
        } else if let Some(s) = state.filter(|s| !matches!(*s, "connected" | "degraded")) {
            why = format!("peer {s}");
        } else {
            return Ok(());
        }
    }
    Err(why)
}

/// Why the peer `name` in a `_acpmux/peers` answer will not list a moved chat within the
/// arrival bound: its link is offline (never reached and its attempts failed, or removed), idle
/// (nothing opened it; this wait only lists, and a list never dials), or a person must act (its
/// token refused, the peer too old). None while it is up or on its way.
pub(super) fn link_gone(peers: &Value, name: &str) -> Option<String> {
    let peer = peers
        .get("peers")
        .and_then(Value::as_array)?
        .iter()
        .find(|p| p.get("name").and_then(Value::as_str) == Some(name))?;
    let link = peer.get("link").or_else(|| peer.get("state")).and_then(Value::as_str)?;
    if !matches!(link, "offline" | "idle" | "authFailed" | "updateRequired") {
        return None;
    }
    Some(match peer.get("error").and_then(Value::as_str) {
        Some(error) => format!("peer {link}: {error}"),
        None => format!("peer {link}"),
    })
}

#[cfg(test)]
pub(super) async fn await_arrival(
    observer: &Client,
    entries: &[(String, String)],
    bound: std::time::Duration,
    poll: std::time::Duration,
) -> Vec<(String, String)> {
    await_arrival_with_schedule(observer, entries, bound, &[poll]).await
}

/// Waits, at most `bound`, asking on `schedule` (one request for all still waited on), until
/// `observer` lists every moved chat in `entries` as reachable on its new machine (`arrived`).
async fn await_arrival_with_schedule(
    observer: &Client,
    entries: &[(String, String)],
    bound: std::time::Duration,
    schedule: &[std::time::Duration],
) -> Vec<(String, String)> {
    let deadline = tokio::time::Instant::now() + bound;
    let mut left = entries.to_vec();
    // Chats already named late because their peer link is offline.
    let mut done: Vec<(String, String)> = Vec::new();
    let mut attempt = 0usize;
    loop {
        let keys: Vec<&str> = left.iter().map(|(key, _)| key.as_str()).collect();
        let reply = observer
            .request(method::MUX_INFO, json!({"sessionIds": keys, "row": true}))
            .await
            .map_err(|e| format!("{e:#}"));
        let mut late = Vec::new();
        for (key, id) in &left {
            let why = match &reply {
                Ok(r) => arrived(r, id).err(),
                Err(e) => Some(e.clone()),
            };
            if let Some(why) = why {
                late.push((key.clone(), id.clone(), why));
            }
        }
        let step = arrival_poll_step(schedule, attempt);
        attempt = attempt.saturating_add(1);
        if late.is_empty() || tokio::time::Instant::now() + step > deadline {
            return done
                .into_iter()
                .chain(late.into_iter().map(|(_, id, why)| (id, why)))
                .collect();
        }
        // A chat whose peer link is offline is not coming within the bound: name it now.
        let mut gone = Vec::new();
        if late.iter().any(|(key, _, _)| key.contains('/'))
            && let Ok(peers) = observer.request("_acpmux/peers", json!({})).await
        {
            late.retain(|(key, id, _)| {
                let peer = key.split_once('/').map(|(peer, _)| peer);
                match peer.and_then(|peer| link_gone(&peers, peer)) {
                    Some(why) => {
                        gone.push((id.clone(), why));
                        false
                    }
                    None => true,
                }
            });
        }
        done.extend(gone);
        if late.is_empty() {
            return done;
        }
        left = late.into_iter().map(|(key, id, _)| (key, id)).collect();
        tokio::time::sleep(step).await;
    }
}

/// After the moves: done only once this machine lists each moved chat where it went,
/// reachable, else `ls` right after shows it unknown, its peer reconnecting (item D). One wait
/// for them all; a chat still not listed at the bound is named, and still moved.
pub(super) async fn settle_arrivals(observer: &Client, outcomes: &mut [Outcome]) {
    let there: Vec<(String, String)> = outcomes
        .iter()
        .filter(|o| o.moved)
        .filter_map(|o| Some((o.arrival_key.clone()?, o.there.clone()?)))
        .collect();
    let who = match there.as_slice() {
        [] => return,
        [(_, id)] => outcomes
            .iter()
            .find(|o| o.there.as_deref() == Some(id.as_str()))
            .map_or_else(|| id.clone(), |o| o.name.clone()),
        many => format!("{} chats", many.len()),
    };
    let step = "waiting until this machine lists it reachable where it went";
    let late = waiting(
        &who,
        step,
        await_arrival_with_schedule(observer, &there, ARRIVAL_WAIT, ARRIVAL_POLL_RAMP),
    )
    .await;
    for o in outcomes.iter_mut().filter(|o| o.moved && o.arrival_key.is_some()) {
        let why = late.iter().find(|(id, _)| o.there.as_deref() == Some(id.as_str()));
        o.reachable = Some(why.is_none());
        if let Some((_, why)) = why {
            eprintln!(
                "move: {}: moved to {}, but this machine does not list it reachable there \
                 ({why}); it runs there, and `acpmux ls` shows it once the link is up",
                o.name,
                o.host.as_deref().unwrap_or("?"),
            );
        }
    }
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    /// `ARRIVAL_POLL_RAMP` checks immediately and then ramps 5ms -> 10ms -> 25ms -> 50ms,
    /// saving ~35-45ms on fast arrivals compared to a fixed 50ms sleep.
    #[tokio::test(start_paused = true)]
    #[cfg(unix)]
    async fn arrival_poll_ramp_wakes_in_milliseconds_instead_of_fixed_50ms() {
        use crate::rpc::Message;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        let row = |state: &str| json!({"rows": [{"sessionId": "s1", "peer": "t", "stale": false, "peerState": state}]});
        let replies = [
            json!({"rows": []}),
            row("connected"),
            json!({"rows": []}),
            json!({"rows": []}),
            json!({"rows": []}),
            row("connected"),
        ];
        let socket_dir = tempfile::tempdir().unwrap();
        let socket = socket_dir.path().join("daemon.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let _server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (rd, mut wr) = stream.into_split();
            let mut lines = BufReader::new(rd).lines();
            let mut idx = 0usize;
            while let Ok(Some(line)) = lines.next_line().await {
                let Message::Request { id, method: called, .. } = Message::parse(&line).unwrap()
                else {
                    panic!("expected a request");
                };
                let reply = match called.as_str() {
                    method::INITIALIZE => json!({}),
                    "_acpmux/peers" => json!({"peers": [{"name": "t", "link": "reconnecting"}]}),
                    _ => {
                        let r = replies.get(idx).cloned().unwrap_or_else(|| row("connected"));
                        idx += 1;
                        r
                    }
                };
                wr.write_all(Message::ok(id, reply).to_line().as_bytes()).await.unwrap();
            }
        });
        let client = Client::connect(&socket).await.unwrap();
        let one = vec![("t/s1".to_owned(), "s1".to_owned())];
        let started = tokio::time::Instant::now();
        assert_eq!(
            await_arrival_with_schedule(&client, &one, ARRIVAL_WAIT, ARRIVAL_POLL_RAMP).await,
            vec![]
        );
        assert_eq!(
            started.elapsed(),
            std::time::Duration::from_millis(5),
            "2nd-poll arrival should finish after 5ms instead of 50ms"
        );
        let started = tokio::time::Instant::now();
        assert_eq!(
            await_arrival_with_schedule(&client, &one, ARRIVAL_WAIT, ARRIVAL_POLL_RAMP).await,
            vec![]
        );
        assert_eq!(
            started.elapsed(),
            std::time::Duration::from_millis(40),
            "4th-poll arrival should finish after 5+10+25=40ms instead of 150ms"
        );
    }
}
