//! `diff.comments.send`: one review handed to an acpmux chat as one queued
//! prompt, then the sent comments cleared.
//!
//! A key is bound to its request before anything leaves: the request's
//! fingerprint is written to a reservation file (`diff-comments/sends/<sha256
//! of the key>.json`) under a per-key lock, and a request under the same key
//! with other arguments is `idempotency.conflict` from then on. So a send
//! whose acknowledgement was lost can only be retried as itself, and acpmux's
//! duplicate acknowledgement never clears comments it did not receive.
//! Attempts under one key run one at a time; the root's lock is taken only
//! for the clear. The reservation goes once the ledger holds the result, or
//! when acpmux refused the prompt (nothing was taken).
//!
//! The acpmux prompt id is the caller's idempotency key, as required by the
//! operation contract. Retries therefore address the same acpmux prompt.
//!
//! With `threads: true` the session host writes the prompt itself from the
//! named threads (`thread::render`; `text`, when given, is the reviewer's
//! note at its top) and, once acpmux takes it, marks what it carried as read
//! instead of removing the comments, so the agent's answers come back to the
//! same threads.

use std::collections::HashMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::{
    MAX_PROMPT_BYTES, Store, acp_session, chase, cleared, fingerprint, ids, io_failed, mutate,
    prompt, thread, versions,
};
use crate::Mux;
use crate::git_ops::checkpoint::ledger;
use crate::git_ops::checkpoint::store::{hex, private_directory, read_json, write_json};
use crate::mux::agent_message_pump::{Handover, PHONE_REMOVED, PhoneWait};
use crate::resource::ResourceError;
use crate::resource_router::ParsedResourceRequest;

const OPERATION: &str = "diff.comments.send";
/// The reservations' folder, under the diff comment store.
const RESERVATIONS: &str = "sends";

/// A key's reservation: the request it was first used for.
#[derive(Serialize, Deserialize)]
struct Reservation {
    key: String,
    fingerprint: Value,
}

/// Hands the review to its acpmux session through `acp_prompt`.
pub(super) fn send(
    mux: &Arc<Mux>,
    store: &Store,
    request: &ParsedResourceRequest,
    root: &str,
) -> Result<Value, ResourceError> {
    send_with(mux, store, request, root, |phone, session, prompt_id, text, meta| {
        (crate::server_hooks::server_hooks().acp_prompt_diff_comments)(
            mux, phone, session, prompt_id, text, meta,
        )
    })
}

/// Hands `text` to the acpmux session `acp_session` through `hand_over` as
/// one queued prompt, then removes the sent comments, as a delete with the
/// same `ids` and `versions` does. Returns `{sent, cleared}`. `hand_over`'s
/// first argument is the paired phone whose daemon lane sent the review
/// (`ParsedResourceRequest::phone_lane`): the prompt goes as that phone (T45).
pub(super) fn send_with(
    mux: &Arc<Mux>,
    store: &Store,
    request: &ParsedResourceRequest,
    root: &str,
    hand_over: impl FnOnce(Option<&str>, &str, &str, String, Value) -> Handover,
) -> Result<Value, ResourceError> {
    let acp_session = acp_session(&request.fields)?;
    let threads = threaded(&request.fields)?;
    // A threaded send's text is an optional note; the prompt is the daemon's.
    let note = if threads { note(&request.fields)? } else { Some(prompt(&request.fields)?) };
    let ids = ids(&request.fields)?;
    if ids.is_empty() {
        return Err(ResourceError::validation_invalid(Some("ids"), "a send names at least one id"));
    }
    let versions = versions(&request.fields, !threads)?;
    let key = crate::git_ops::checkpoint::mutation_key(request);
    let fingerprint = fingerprint(request);
    let reservation = reservation_path(store, &key);
    sweep_reservations(mux, store);
    one_attempt_per_key(&reservation, || {
        // A retry of a send that finished answers as the first did and sends nothing.
        if let Some(replayed) = ledger::prior(mux, &key, OPERATION, &fingerprint)? {
            return Ok(replayed);
        }
        let prompt_id = prompt_id(&key);
        // The threaded prompt: what the named threads hold that the agent has not read.
        let (text, carried) = if threads {
            let file = store.read(root).map_err(|error| io_failed(OPERATION, &error))?;
            let Some((text, carried)) = thread::render(&file, root, &ids, note) else {
                let message = "the named threads hold nothing the agent has not read";
                return Err(failed("nothing_to_send", message.to_owned()));
            };
            if text.len() > MAX_PROMPT_BYTES {
                let message =
                    format!("the review is over {MAX_PROMPT_BYTES} bytes; send fewer threads");
                return Err(failed("prompt_too_large", message));
            }
            (text, carried)
        } else {
            (note.unwrap_or_default().to_owned(), Vec::new())
        };
        reserve(&reservation, &key, &fingerprint)?;
        // Queued behind a running turn, never steered into it, and marked a
        // resend so acpmux answers a prompt id it already took, even from
        // its log, without running it again.
        let meta = json!({"steer": false, "promptId": prompt_id, "resend": true});
        match hand_over(request.phone_lane.as_deref(), acp_session, &prompt_id, text, meta) {
            Handover::Delivered => {}
            Handover::Unreachable => {
                release(&reservation);
                let message = format!(
                    "nothing was sent: acpmux on this machine is not running or runs no \
                     session {acp_session}"
                );
                return Err(failed("no_session", message));
            }
            Handover::PhoneWaits(wait) => {
                release(&reservation);
                return Err(failed("no_session", format!("nothing was sent: {}", waits_for(wait))));
            }
            Handover::Failed(error) => {
                release(&reservation);
                return Err(failed("send_failed", format!("acpmux refused the prompt: {error}")));
            }
            Handover::PhoneRemoved => {
                release(&reservation);
                let message = format!("acpmux refused the prompt: {PHONE_REMOVED}");
                return Err(failed("send_failed", message));
            }
            // The key stays bound to this request: only the same send may retry it.
            Handover::Unsettled(why) => {
                let message = format!(
                    "{why}; the agent may have taken the prompt, and a retry with the same \
                     idempotency key runs it once"
                );
                return Err(failed("send_unsettled", message));
            }
        }
        let value = if threads {
            let sent = carried.len();
            let value = mutate(mux, store, request, root, |file, _| {
                let marked = thread::mark_sent(file, &carried, &prompt_id);
                // What it carried now awaits this session's answer (`chase.rs`).
                let ids: Vec<String> = carried.iter().map(|thread| thread.id.clone()).collect();
                let lane = request.phone_lane.as_deref();
                chase::mark_awaiting(file, &ids, acp_session, lane, super::now_ms());
                Ok((json!({"sent": sent, "cleared": [], "threads": marked}), true))
            })?;
            chase::arm(mux, store.directory.clone(), root.to_owned());
            value
        } else {
            let sent = ids.len();
            mutate(mux, store, request, root, |file, _| Ok(cleared(file, &ids, &versions, sent)))?
        };
        // The ledger answers the key from here on.
        release(&reservation);
        Ok(value)
    })
}

/// The acpmux prompt id of `key`'s send from this daemon session: stable
/// across retries and restarts, distinct between sessions.
pub(super) fn prompt_id(key: &str) -> String {
    key.to_owned()
}

/// Removes reservations whose mutation was committed before the process lost
/// the chance to release the file. Unsettled and malformed reservations stay
/// so they continue to bind their original idempotency key.
pub(super) fn sweep_reservations(mux: &Arc<Mux>, store: &Store) {
    let directory = store.directory.join(RESERVATIONS);
    let Ok(entries) = std::fs::read_dir(directory) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(reservation) = read_json::<Reservation>(&path).ok().flatten() else { continue };
        if ledger::prior(mux, &reservation.key, OPERATION, &reservation.fingerprint)
            .ok()
            .flatten()
            .is_some()
        {
            let _ = std::fs::remove_file(path);
        }
    }
}

pub(super) fn reservation_path(store: &Store, key: &str) -> PathBuf {
    let name = format!("{}.json", hex(&Sha256::digest(key.as_bytes())));
    store.directory.join(RESERVATIONS).join(name)
}

/// Binds `key` to `fingerprint`, or `idempotency.conflict` when it is
/// already bound to another request.
pub(super) fn reserve(path: &Path, key: &str, fingerprint: &Value) -> Result<(), ResourceError> {
    let existing: Option<Reservation> =
        read_json(path).map_err(|error| io_failed(OPERATION, &error))?;
    match existing {
        Some(reservation) if reservation.key == key && reservation.fingerprint == *fingerprint => {
            Ok(())
        }
        Some(_) => Err(ResourceError::idempotency_conflict(key, OPERATION)),
        None => {
            let write = || -> io::Result<()> {
                private_directory(path.parent().unwrap_or(path))?;
                let reservation =
                    Reservation { key: key.to_owned(), fingerprint: fingerprint.clone() };
                write_json(path, &reservation)
            };
            write().map_err(|error| io_failed(OPERATION, &error))
        }
    }
}

/// Drops a reservation. A leftover one only binds its key to its first
/// request, which the ledger then does anyway.
fn release(path: &Path) {
    let _ = std::fs::remove_file(path);
}

/// Runs `body` as the only attempt of the key `reservation` stands for, in
/// every connection of this daemon.
fn one_attempt_per_key<T>(reservation: &Path, body: impl FnOnce() -> T) -> T {
    static LOCKS: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>> = OnceLock::new();
    let locks = LOCKS.get_or_init(Mutex::default);
    let lock = locks
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .entry(reservation.to_path_buf())
        .or_default()
        .clone();
    let result = {
        let _guard = lock.lock().unwrap_or_else(PoisonError::into_inner);
        body()
    };
    // The map keeps a key's lock only while an attempt holds or waits on it.
    let mut held = locks.lock().unwrap_or_else(PoisonError::into_inner);
    if Arc::strong_count(&lock) <= 2 {
        held.remove(reservation);
    }
    result
}

/// `threads`: absent or a bool.
fn threaded(fields: &serde_json::Map<String, Value>) -> Result<bool, ResourceError> {
    match fields.get("threads") {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(threads)) => Ok(*threads),
        Some(_) => {
            Err(ResourceError::validation_invalid(Some("threads"), "threads must be a bool"))
        }
    }
}

/// A threaded send's `text`: an optional note of at most 256 KiB.
fn note(fields: &serde_json::Map<String, Value>) -> Result<Option<&str>, ResourceError> {
    match fields.get("text") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) if text.len() <= MAX_PROMPT_BYTES => Ok(Some(text.as_str())),
        Some(_) => Err(ResourceError::validation_invalid(
            Some("text"),
            format!("text must be a note of at most {MAX_PROMPT_BYTES} bytes"),
        )),
    }
}

/// Why a paired phone's review waits, told to the phone (pending: the words its lane says,
/// `PHONE_LANE_PENDING`).
fn waits_for(wait: PhoneWait) -> &'static str {
    match wait {
        PhoneWait::Pending => {
            "this Mac is still setting up this phone's access; try again in a moment"
        }
        PhoneWait::AccessChanged => {
            "this phone's access to this Mac changed while the review was on its way; send it again"
        }
    }
}

fn failed(reason: &str, message: String) -> ResourceError {
    ResourceError::operation_failed(OPERATION, reason, json!({"message": message}))
}
