//! RFD 0082 path 3: a `session/prompt` still running at a take-over moves with its connection.
//!
//! The connection notes each prompt it reads ([`note`]): its request id, its chat and its prompt
//! id. A prompt that came with no prompt id gets one here, as the hub would give it at
//! admission, so the turn is known by it before it runs. When the connection is captured, its
//! running requests may be only such prompts ([`settled`]); the state frame carries them
//! ([`frame`], frame `v: 2`). The next daemon replays each as an `_acpmux/wait` for the prompt's
//! outcome under the client's own request id ([`replay`]). `Hub::prompt_outcome` waits for the
//! adopted turn's real end, so the client reads that turn's answer, not `daemon.restarting`.
//! The replayed wait is itself a carried prompt, so the next take-over moves it again.
//!
//! The next daemon asks for this (`listener_handover::PARAM_PROMPTS`); one that does not, an
//! older one, leaves the prompt with its connection on the old daemon, as before.

use super::conn_handover::Movable;
use super::*;
use crate::rpc::Id;

/// Prompts one connection notes; the oldest goes first (it then holds its connection back).
const HELD_MAX: usize = 64;
/// The `_meta.acpmux` flags that tie a prompt to its reader: such a prompt is not carried.
const READER_TIED: [&str; 5] =
    [crate::rpc::READS_REPLY_META, "wakeOrFail", "steerOnly", "interrupt", "steerNow"];

/// The prompts a connection read, by request id.
#[derive(Default)]
pub(crate) struct Held(std::sync::Mutex<Vec<Carried>>);

struct Carried {
    id: Id,
    session: String,
    prompt: String,
}

impl Held {
    fn lock(&self) -> std::sync::MutexGuard<'_, Vec<Carried>> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

/// The connection read request `id` of `method`. True: a frame carries it while it runs (noted).
pub(super) fn note(movable: &Movable, id: &Id, method: &str, params: Option<&mut Value>) -> bool {
    let Some(params) = params else {
        return false;
    };
    let carried = match method {
        method::SESSION_PROMPT => prompt(params),
        method::MUX_WAIT => outcome_wait(params),
        _ => None,
    };
    let Some((session, prompt)) = carried else {
        return false;
    };
    let mut held = movable.prompts.lock();
    held.retain(|c| c.id != *id);
    if held.len() >= HELD_MAX {
        held.remove(0);
    }
    held.push(Carried { id: id.clone(), session, prompt });
    true
}

/// A plain prompt's chat and prompt id, the id stamped when it came with none.
fn prompt(params: &mut Value) -> Option<(String, String)> {
    let session = params.get("sessionId")?.as_str()?.to_owned();
    let mux = params.pointer("/_meta/acpmux");
    if mux.is_some_and(|m| !m.is_object())
        || params.get("_meta").is_some_and(|m| !m.is_object())
        || READER_TIED.iter().any(|k| mux.and_then(|m| m.get(*k)) == Some(&json!(true)))
    {
        return None;
    }
    if let Some(id) = mux.and_then(|m| m.get("promptId")) {
        let id = id.as_str().filter(|id| !id.is_empty())?;
        return Some((session, id.to_owned()));
    }
    let id = uuid::Uuid::now_v7().to_string();
    let meta = params.as_object_mut()?.entry("_meta").or_insert_with(|| json!({}));
    let mux = meta.as_object_mut()?.entry("acpmux").or_insert_with(|| json!({}));
    mux.as_object_mut()?.insert("promptId".to_owned(), json!(id));
    Some((session, id))
}

/// A wait for one prompt's outcome (as [`replay`] sends): its chat and prompt id.
fn outcome_wait(params: &Value) -> Option<(String, String)> {
    if params.get("until") != Some(&json!(["promptOutcome"])) {
        return None;
    }
    let session = params.get("sessionId")?.as_str()?.to_owned();
    let prompt = params.get("promptId")?.as_str().filter(|id| !id.is_empty())?.to_owned();
    Some((session, prompt))
}

/// Whether every request the connection still runs is a prompt the next daemon takes.
pub(super) fn settled(conn: &Conn, movable: &Movable) -> bool {
    // An answer taken off the map may not be queued yet: the fence pushed before it would leave
    // it behind on this daemon, so every answer finish took is queued first. The map is read
    // before the count: `finish` counts an answer before it takes it off the map.
    if conn.in_flight.quiet() {
        return true;
    }
    if !crate::daemon::listener_handover::takes_prompts() {
        return false;
    }
    let (running, _) = conn.in_flight.states();
    if conn.in_flight.owed() > 0 {
        return false;
    }
    let held = movable.prompts.lock();
    running.iter().all(|id| held.iter().any(|c| c.id == *id))
}

/// The running prompts, as the state frame carries them.
pub(super) fn frame(conn: &Conn, movable: &Movable) -> Vec<Value> {
    let (running, _) = conn.in_flight.states();
    let held = movable.prompts.lock();
    held.iter()
        .filter(|c| running.contains(&c.id))
        .map(|c| json!({"id": c.id, "session": c.session, "promptId": c.prompt}))
        .collect()
}

/// The next daemon's requests for the carried prompts' answers, under the client's own ids.
pub(super) fn replay(state: &Value) -> Option<Vec<String>> {
    let Some(prompts) = state.get("prompts") else {
        return Some(Vec::new());
    };
    let mut lines = Vec::new();
    for p in prompts.as_array()? {
        let params = json!({
            "sessionId": p.get("session")?.as_str()?,
            "until": ["promptOutcome"],
            "promptId": p.get("promptId")?.as_str()?,
        });
        let id = p.get("id").filter(|id| id.is_string() || id.is_number())?;
        lines.push(
            json!({"jsonrpc": "2.0", "id": id, "method": method::MUX_WAIT, "params": params})
                .to_string(),
        );
    }
    Some(lines)
}
