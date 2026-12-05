//! What `cmux dev stress-mock` takes down: `run --churn`'s retire-and-open step, and `clear`, which
//! ends every chat of the rig's and checks that none is left before it takes the mock's profile off.

use std::path::Path;
use std::time::Duration;

use cmux_mock_codex::rng::Rng;
use serde_json::{Value, json};

use super::plan::{self, PROFILE, Seat};
use super::target::Target;
use super::{Link, load_state, open_seat, reload_config, save_state, seated_sessions};
use crate::cli::GlobalArgs;

/// The waits between a failed close or kill and the next try.
const RETRY_GAPS: [Duration; 2] = [Duration::from_millis(500), Duration::from_millis(1000)];

/// One step of `run --churn`: retires a random live seat (its workspace closed through the app's
/// daemon, its chat ended) and opens a new one in its place: no profile write and no config
/// reload, so acpmux keeps every other harness as it was. The new chat's session; None when no
/// seat is left (`clear` ran). A seat whose workspace would not close stays in the state, for
/// `clear`.
pub(super) async fn churn_once(
    client: &acpmux::client::Client,
    target: &Target,
    groups: usize,
    rng: &mut Rng,
) -> Result<Option<String>, String> {
    let state = load_state(target);
    let live: Vec<&Seat> = state.seats.iter().filter(|s| s.session.is_some()).collect();
    let Some(last) = live.len().checked_sub(1) else { return Ok(None) };
    let pick = usize::try_from(rng.range(0, u64::try_from(last).unwrap_or(0))).unwrap_or(0);
    let Some(old) = live.get(pick).map(|s| (*s).clone()) else { return Ok(None) };
    close_workspace(target, &old.key).await?;
    if let Some(session) = &old.session {
        // One it could not end is still on the mock's harness: `clear` finds it there.
        let _ = end_chat(client, session).await;
    }
    let index = plan::next_index(&state.seats, state.next_index);
    let mut seat = plan::seat_at(index, groups, uuid::Uuid::new_v4().to_string());
    let opened = open_seat(client, target, &seat).await;
    // `clear` removed the state meanwhile: the new chat is not kept.
    if !target.state_file().exists() {
        if let Ok(session) = &opened {
            let _ = close_workspace(target, &seat.key).await;
            let _ = end_chat(client, session).await;
        }
        return Ok(None);
    }
    let mut state = load_state(target);
    state.seats.retain(|s| s.key != old.key);
    state.next_index = state.next_index.max(index.saturating_add(1));
    let made = match opened {
        Ok(session) => {
            seat.session = Some(session.clone());
            state.seats.push(seat);
            Ok(Some(session))
        }
        Err(why) => Err(format!("retired {}, and no chat opened in its place: {why}", old.name)),
    };
    save_state(target, &state)?;
    made
}

/// Closes the workspace `key` in the DEV app, its terminals too, through the app's own daemon
/// socket (derived from the tag). True when this closed it, false when it was already gone; a
/// refusal is tried twice more, then returned.
async fn close_workspace(target: &Target, key: &str) -> Result<bool, String> {
    let socket = cmux_tui_core::server::try_default_socket_path(&target.app_session)
        .map_err(|e| format!("the {} app's daemon socket: {e:#}", target.tag))?;
    let global = GlobalArgs { socket: Some(socket), ..GlobalArgs::default() };
    let mut last = String::new();
    for attempt in 0..3usize {
        let request = json!({"cmd": "close-workspace", "key": key, "end_terminals": true});
        let g = global.clone();
        match tokio::task::spawn_blocking(move || crate::cli::ext::daemon_call(&g, request)).await {
            Ok(Ok(Ok(_))) => return Ok(true),
            Ok(Ok(Err(refused))) if refused.contains("unknown workspace key") => return Ok(false),
            Ok(Ok(Err(refused))) => last = refused,
            Ok(Err(e)) => last = e,
            Err(e) => last = e.to_string(),
        }
        if attempt < 2 {
            // Retry backoff for a busy or restarting daemon, not a wait for a known event.
            tokio::time::sleep(
                RETRY_GAPS.get(attempt).copied().unwrap_or(Duration::from_millis(500)),
            )
            .await;
        }
    }
    Err(format!("workspace {key} would not close: {last}"))
}

/// Ends the chat `session` for good (`_acpmux/kill` with purge).
async fn end_chat(client: &acpmux::client::Client, session: &str) -> Result<(), String> {
    client
        .request(acpmux::rpc::method::MUX_KILL, json!({"sessionId": session, "purge": true}))
        .await
        .map(|_| ())
        .map_err(|e| format!("{session}: {e:#}"))
}

/// How long `clear` waits for the app's acpmux to answer again before it gives up.
const CLEAR_WAIT: Duration = Duration::from_secs(30);

pub(super) async fn clear(target: &Target) -> Result<Value, String> {
    let mut state = load_state(target);
    let link = Link::new(target.clone());
    link.first().await?;
    let (mut closed, mut ended) = (0_usize, 0_usize);
    // The workspaces, by key: every seat's, terminal's and page's. One that will not close stays
    // listed.
    let keys: Vec<String> = state
        .seats
        .iter()
        .map(|s| s.key.clone())
        .chain(state.extras.iter().filter_map(|e| e.key.clone()))
        .collect();
    let (mut stuck, mut refusal) = (Vec::<String>::new(), None);
    for key in &keys {
        match close_workspace(target, key).await {
            Ok(true) => closed = closed.saturating_add(1),
            Ok(false) => {}
            Err(why) => {
                refusal.get_or_insert(why);
                stuck.push(key.clone());
            }
        }
    }
    // The chats: the seats', and every other one acpmux has that is the rig's (a seat dropped
    // from the state, a seed stopped part way, an older seed's chats under Codex's ids). On
    // 2026-12-05 a clear that ignored failed kills ended 88 of 500 and said ok: the other 412
    // stayed live on the build's `codex` harness.
    let mut chats: std::collections::BTreeSet<String> =
        seated_sessions(&state).into_iter().collect();
    let client = link.within(CLEAR_WAIT).await?;
    chats.extend(rig_sessions(&client, target).await?);
    for session in &chats {
        if end_chat_on(&link, session).await {
            ended = ended.saturating_add(1);
        }
    }
    let client = link.within(CLEAR_WAIT).await?;
    let left = rig_sessions(&client, target).await?;
    if stuck.is_empty() && left.is_empty() {
        let _ = std::fs::remove_file(target.state_file());
        let _ = std::fs::remove_dir_all(target.projects());
        // The mock's harness is gone, and the build's Codex is its own again.
        target.restore_profile()?;
        if let Ok(client) = link.within(CLEAR_WAIT).await {
            let _ = reload_config(&client).await;
        }
        let say = format!(
            "stress-mock: cmux DEV {}: closed {closed} workspaces, ended {ended} chats, none left",
            target.tag
        );
        return Ok(json!({"ok": true, "say": say, "closed": closed, "ended": ended, "left": 0}));
    }
    // What is left stays listed, and the mock's profile stays: a chat left on an older seed's
    // Codex ids would run the real Codex once they are the build's own again.
    state
        .seats
        .retain(|s| stuck.contains(&s.key) || s.session.as_ref().is_some_and(|x| left.contains(x)));
    state.extras.retain(|e| e.key.as_ref().is_some_and(|k| stuck.contains(k)));
    save_state(target, &state)?;
    Err(format!(
        "closed {closed} workspaces and ended {ended} chats, but {} workspaces would not close{} \
         and {} chats are still there; the mock's profile stays until they are gone: run clear \
         again",
        stuck.len(),
        refusal.map(|why| format!(" ({why})")).unwrap_or_default(),
        left.len()
    ))
}

/// Every chat acpmux lists that is the rig's: on the mock's harness, or in the rig's project
/// folders (where an older seed's chats under Codex's ids ran).
pub(super) async fn rig_sessions(
    client: &acpmux::client::Client,
    target: &Target,
) -> Result<Vec<String>, String> {
    let reply = client
        .whole_list(acpmux::rpc::method::MUX_SESSIONS, json!({}))
        .await
        .map_err(|e| format!("acpmux did not list its chats: {e:#}"))?;
    Ok(rig_rows(&reply, &target.projects()))
}

/// The session ids in a `_acpmux/sessions` reply that are the rig's ([`rig_sessions`]).
pub(super) fn rig_rows(reply: &Value, projects: &Path) -> Vec<String> {
    let rows = reply.get("sessions").and_then(Value::as_array).into_iter().flatten();
    rows.filter(|row| {
        row.get("harness").and_then(Value::as_str) == Some(PROFILE)
            || row
                .get("cwd")
                .and_then(Value::as_str)
                .is_some_and(|c| Path::new(c).starts_with(projects))
    })
    .filter_map(|row| row.get("sessionId").and_then(Value::as_str).map(str::to_owned))
    .collect()
}

/// [`end_chat`], tried three times, each on a connection made again when the app went away.
async fn end_chat_on(link: &Link, session: &str) -> bool {
    for attempt in 0..3usize {
        let Ok(client) = link.within(CLEAR_WAIT).await else { return false };
        if end_chat(&client, session).await.is_ok() {
            return true;
        }
        if attempt < 2 {
            // Retry backoff for a busy or restarting daemon, not a wait for a known event.
            tokio::time::sleep(
                RETRY_GAPS.get(attempt).copied().unwrap_or(Duration::from_millis(500)),
            )
            .await;
        }
    }
    false
}
