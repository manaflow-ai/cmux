//! Part of `Hub`; see `hub/mod.rs`. A peer-accepted message, until nothing can lose it (#37284
//! review: "make the copy the only proof", "protect, don't reopen").
//!
//! - Pinned: [`pin`] reads the session (id, generation `createdAt`, link) first,
//!   [`name_generation`] names it, [`accepted`] records against the pin; a remade id is stale.
//! - Open (`Delivery::open_on_peer`): the peer's disk may lose it (older snapshot, moved
//!   session); "accepted"/"duplicate" don't survive that.
//! - Proven: once the owner's copy of the pinned generation wrote the prompt's records, the
//!   delivery holds all of them ([`take_proof`]), past copy bounds, queue overflow, eviction.
//!   Never resent: restore gives them back (`peer_snapshot/restore.rs`, [`proofs_past`]) unless
//!   the copy missed part of the life and that restarts work ([`whole`]): then it stays open. No
//!   kept copy: it goes back; refused: redelivered ([`unproven`]).
//! - Released ([`step`]): a later link's journal of that generation holds each record
//!   ([`Hub::proof_held`]); or fails with why: other history, stale generation, or lapsed past
//!   `outbox::OPEN_ON_PEER_FOR_MS`. Never a quiet drop.
//! - Unproven, or not rerunnable from its records ([`rerunnable`]: e.g. hidden attachment
//!   context): resent on every peer link while open, same prompt id and pin ([`again_request`],
//!   `server/outbox.rs` `redeliver_open`); a holder answers its first outcome, stale or refused
//!   fails. A restored cut attachment turn reruns whole on that resend ([`RERUN_ON_RESEND`]).
//!
//! Cost: a proven delivery holds its prompt's records until the peer's next link shows them,
//! at most 30 days.

use super::Hub;
use super::outbox::{Delivery, Outbox, Pin, Proof, State};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};

/// `target`'s peer session now; None if local or unlisted.
pub(crate) fn pin(hub: &Hub, target: &str) -> Option<Pin> {
    if hub.resolve(target).is_ok() {
        return None;
    }
    let (peer, session, row) = hub.resolve_remote(target)?;
    let generation = row.get("createdAt").and_then(Value::as_u64)?;
    Some(Pin {
        peer: peer.name.clone(),
        session,
        generation,
        link: (peer.generation, peer.link_epoch()),
    })
}

/// Names the pinned generation in `request` (`_meta.acpmux.sessionCreatedAt`).
pub(crate) fn name_generation(request: &mut Value, pin: Option<&Pin>) {
    let Some(pin) = pin else { return };
    if let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        mux.insert("sessionCreatedAt".into(), json!(pin.generation));
    }
}

/// A resend of `d`'s prompt id to its pinned session (`pin.peer`/`pin.session`) and generation
/// (#37284 review at 4bce04df, F2): re-resolving a renamed `peer/name` refused it as stale for good.
pub(crate) fn again_request(d: &Delivery, pin: &Pin) -> Value {
    let mut request = d.request.clone();
    if let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        mux.insert("resend".into(), json!(true));
    }
    if !crate::hub::journal_restore::rules_of_4bce()
        && let Some(fields) = request.as_object_mut()
    {
        fields.insert("sessionId".into(), json!(format!("{}/{}", pin.peer, pin.session)));
    }
    name_generation(&mut request, Some(pin));
    request
}

/// Accepted (a duplicate too): delivered, and open on the peer if pinned.
pub(crate) fn accepted(d: &mut Delivery, pin: Option<Pin>, answer: Value) {
    d.state = State::Delivered;
    d.open_on_peer = pin.is_some();
    d.pin = pin;
    d.error = None;
    d.accepted = Some(answer);
}

/// `record` says `prompt_id` waits or ran (0c98c292's rules).
#[cfg(test)]
pub(crate) fn names_prompt(record: &Value, prompt_id: &str) -> bool {
    !prompt_id.is_empty()
        && matches!(kind(record), "queued" | "user_message")
        && prompt_of(record) == Some(prompt_id)
}

fn kind(r: &Value) -> &str {
    r.get("kind").and_then(Value::as_str).unwrap_or_default()
}

fn seq(r: &Value) -> Option<u64> {
    r.get("seq").and_then(Value::as_u64)
}

/// The prompt a journal record names (`msg.promptId`).
pub(crate) fn prompt_of(r: &Value) -> Option<&str> {
    r.pointer("/msg/promptId").and_then(Value::as_str)
}

fn turn_of(r: &Value) -> Option<&str> {
    r.pointer("/msg/turnId").and_then(Value::as_str)
}

/// Names a prompt or turn (all `peer_snapshot.rs` reports).
pub(crate) fn of_a_prompt(record: &Value) -> bool {
    prompt_of(record).is_some()
        || turn_of(record).is_some()
        || (queue_wide(record) && !crate::hub::journal_restore::rules_of_4dcb())
}

/// Queue-wide: affects prompts in `held`/`promptIds`/`order`, or all if none (#37284 at
/// 4dcbe192, F5).
fn queue_wide(record: &Value) -> bool {
    matches!(kind(record), "queue_paused" | "queue_resumed" | "queue_order")
}

/// Whether queue-wide `record` ([`queue_wide`]) affects prompt `prompt`.
fn affects(record: &Value, prompt: &str) -> bool {
    if !queue_wide(record) || crate::hub::journal_restore::rules_of_4dcb() {
        return false;
    }
    let lists: Vec<&Vec<Value>> = ["held", "promptIds", "order"]
        .iter()
        .filter_map(|k| record.pointer(&format!("/msg/{k}")).and_then(Value::as_array))
        .collect();
    lists.is_empty() || lists.iter().any(|l| l.iter().any(|v| v.as_str() == Some(prompt)))
}

/// Adds `records` of its prompt's life (its prompt or its turns), written on `link`, to `d`'s
/// proof; true if any was new.
pub(crate) fn take_proof(d: &mut Delivery, records: &[Value], link: (u64, u64)) -> bool {
    let prompt = d.prompt_id().to_owned();
    if prompt.is_empty() {
        return false;
    }
    let mut proof = d.proof.take().unwrap_or_else(|| Proof {
        records: Vec::new(),
        link,
        incarnation: incarnation(),
        since: 0,
    });
    let mut turns: HashSet<String> =
        proof.records.iter().filter_map(turn_of).map(str::to_owned).collect();
    let mine = |r: &Value| prompt_of(r) == Some(prompt.as_str());
    turns.extend(records.iter().filter(|r| mine(r)).filter_map(turn_of).map(str::to_owned));
    let mut held: BTreeMap<u64, Value> =
        proof.records.drain(..).filter_map(|r| Some((seq(&r)?, r))).collect();
    let before = held.len();
    for r in records {
        if (mine(r) || turn_of(r).is_some_and(|t| turns.contains(t)) || affects(r, &prompt))
            && let Some(s) = seq(r)
        {
            held.entry(s).or_insert_with(|| r.clone());
        }
    }
    let new = held.len() > before;
    proof.records = held.into_values().collect();
    if !proof.records.is_empty() {
        d.proof = Some(proof);
    }
    new
}

/// Whether restoring only `records` restarts the prompt (`log_load.rs` `settle_restored`): queued
/// last (`restore_queue`), or dequeued/started with no end.
pub(crate) fn restarts(records: &[Value]) -> bool {
    let has = |kinds: &[&str]| records.iter().any(|r| kinds.contains(&kind(r)));
    let ended = has(&["turn_result", "queue_removed", "queue_declined", "prompt_retracted"]);
    let left = has(&["dequeued", "user_message", "turn_started"]);
    !ended && (left || has(&["queued"]))
}

/// Whether `records` plus `images` (ids it can give back) let a machine rerun the prompt whole
/// or know its end: it ended; or all named images are in `images` ([`proof_images`]) and either
/// a waiting `queued` record holds its blocks (`restore_queue`, [`proof_files`]) or its
/// `user_message` holds all the agent got (no hidden context, digest, non-image part) and its turn
/// is cut (`restart_resume.rs`) or unstarted (`unstarted_prompt.rs`). Else
/// only `resend` runs it (#37284 at 07f76930, F2; a088585e, F2).
pub(crate) fn rerunnable(records: &[Value], images: &HashSet<String>) -> bool {
    if ended(records) {
        return true;
    }
    let has = |kinds: &[&str]| records.iter().any(|r| kinds.contains(&kind(r)));
    if !named_images(records).iter().all(|id| images.contains(*id)) {
        return false;
    }
    // A cut turn marked [`RERUN_ON_RESEND`] reruns only via its resend. Only a prompt still
    // queued (no later turn-start record) is put back whole; a started, cut one continues with
    // its text, never its attachment (review of #37284 at fd33a65b, F1).
    if crate::hub::journal_restore::rules_of_fd33() {
        if has(&["queued"]) {
            return true;
        }
    } else if records.iter().any(reruns_on_resend) {
        return false;
    } else if still_waiting(records) {
        return true;
    }
    let mut messages = records.iter().filter(|r| kind(r) == "user_message").peekable();
    messages.peek().is_some()
        && messages.all(|r| {
            let Some(msg) = r.get("msg") else { return false };
            let provenance = msg.pointer("/_meta/provenance/kind").and_then(Value::as_str);
            let apart = msg.get("inlineParts").and_then(Value::as_array).is_some_and(|parts| {
                parts.iter().any(|p| {
                    p.get("text").is_none()
                        && p.get("kind").and_then(Value::as_str) != Some("image")
                })
            });
            msg.get("hiddenContext").is_none()
                && provenance != Some(crate::hub::digest::DIGEST_KIND)
                && !apart
        })
}

/// Whether `records` show the prompt still queued: no start after its last `queued`. Such a
/// prompt is restored whole (review of #37284 at fd33a65b, F1).
fn still_waiting(records: &[Value]) -> bool {
    let Some(last) = records.iter().rposition(|r| kind(r) == "queued") else { return false };
    let left = ["user_message", "turn_started"];
    !records[last + 1..].iter().any(|r| left.contains(&kind(r)))
}

/// Whether `records` show the prompt ended. A cut turn marked [`RERUN_ON_RESEND`] has not
/// (review of #37284 at 4bce04df, F1).
fn ended(records: &[Value]) -> bool {
    let ends = ["turn_result", "queue_removed", "queue_declined", "prompt_retracted"];
    let old = crate::hub::journal_restore::rules_of_4bce();
    records.iter().any(|r| ends.contains(&kind(r)) && (old || !reruns_on_resend(r)))
}

/// A cut turn with an unlogged hidden context is settled; a resend reruns it whole
/// (`log_load.rs` `mark_unknown_outcome`, `prompt_ledger.rs` `logged_prompt`; #37284 at
/// 4bce04df, F1).
pub(crate) const RERUN_ON_RESEND: &str = "rerunOnResend";

/// Whether `record` is a `turn_result` marked [`RERUN_ON_RESEND`].
pub(crate) fn reruns_on_resend(record: &Value) -> bool {
    kind(record) == "turn_result"
        && record.pointer(&format!("/msg/{RERUN_ON_RESEND}")) == Some(&Value::Bool(true))
}

/// [`rerunnable`] at a088585e: started turn or plain `user_message`.
fn rerunnable_at_a088(records: &[Value]) -> bool {
    let has = |kinds: &[&str]| records.iter().any(|r| kinds.contains(&kind(r)));
    if has(&["turn_result", "queue_removed", "queue_declined", "prompt_retracted"])
        || has(&["queued", "turn_started"])
    {
        return true;
    }
    records.iter().filter(|r| kind(r) == "user_message").any(|r| {
        let Some(msg) = r.get("msg") else { return false };
        let images = msg.get("images").and_then(Value::as_array).is_some_and(|i| !i.is_empty());
        msg.get("hiddenContext").is_none() && !images
    })
}

/// Image ids named by a prompt's records (`prompt_images.rs`).
fn named_images(records: &[Value]) -> std::collections::BTreeSet<&str> {
    records
        .iter()
        .filter(|r| matches!(kind(r), "user_message" | "queued" | "queue_updated"))
        .filter_map(|r| r.get("msg"))
        .flat_map(crate::hub::prompt_images::named_ids)
        .collect()
}

/// What a block is to a machine rerunning its prompt; the one place each kind is named
/// (review of #37284 at 77f91e5a, F1). Read by [`proof_needs`] (restore writes,
/// `peer_snapshot/restore.rs`; [`held_ask`]), [`kept_apart`] and [`step`]. Reads no bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Part {
    /// In the records: text (hidden too), links, resource text.
    Carried,
    /// Inline image, unmarked: kept by id; bytes in request.
    Image,
    /// `attach::block`, saved by `attach::receive` as file or image; bytes in request.
    Attachment,
    /// The chat's own upload (`prompt_uploads.rs`): only the machine has it.
    Upload,
    /// Unknown kind: not proven by records alone; delivered again whole.
    Unknown,
}

/// What `block` is to a machine that runs its prompt again ([`Part`]).
pub(crate) fn part(block: &Value) -> Part {
    if crate::attach::any(std::slice::from_ref(block)) {
        return Part::Attachment;
    }
    match crate::prompt_uploads::named_upload(block) {
        Some(Some(_)) => return Part::Upload,
        Some(None) => return Part::Unknown,
        None => {}
    }
    match block.get("type").and_then(Value::as_str) {
        Some("text" | "resource_link") => Part::Carried,
        Some("image") if block.get("data").is_some_and(Value::is_string) => Part::Image,
        Some("resource") if block.pointer("/resource/text").is_some_and(Value::is_string) => {
            Part::Carried
        }
        _ => Part::Unknown,
    }
}

/// Whether the outbox keeps bytes apart (`outbox.rs` `keep_attachments`).
pub(crate) fn kept_apart(blocks: &[Value]) -> bool {
    blocks.iter().any(|b| part(b) == Part::Attachment)
}

/// What a rerun needs ([`proof_needs`]).
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Needs {
    /// Saved files (`queued` links) and bytes; a restore writes them back.
    pub(crate) files: Vec<(std::path::PathBuf, Vec<u8>)>,
    /// Request-held images by id; a restore writes them back.
    pub(crate) images: Vec<(String, Vec<u8>)>,
    /// Uploads (id, name) only the machine has; wait until it shows each.
    pub(crate) uploads: Vec<(String, String)>,
    /// A block [`part`] names as no other kind.
    pub(crate) unknown: bool,
}

/// What rerunning `d`'s prompt needs, by each block's [`part`]; ended: no uploads.
pub(crate) fn proof_needs(d: &Delivery) -> Needs {
    let mut needs = Needs::default();
    let Some(proof) = &d.proof else { return needs };
    let Some(blocks) = d.request.get("prompt").and_then(Value::as_array) else { return needs };
    let saved: HashMap<usize, String> = crate::attach::saved_names(blocks).into_iter().collect();
    let named = named_images(&proof.records);
    let links: Vec<(std::path::PathBuf, String)> = proof
        .records
        .iter()
        .filter(|r| kind(r) == "queued")
        .filter_map(|r| r.pointer("/msg/prompt").and_then(Value::as_array))
        .flat_map(|b| crate::attach::saved_links(b))
        .collect();
    let mut images: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    for (index, block) in blocks.iter().enumerate() {
        let one = std::slice::from_ref(block);
        match part(block) {
            Part::Carried => {}
            kind @ (Part::Image | Part::Attachment) => {
                for (id, bytes) in crate::hub::prompt_images::image_bytes(one) {
                    if named.contains(id.as_str()) {
                        images.insert(id, bytes);
                    }
                }
                let name = saved.get(&index).filter(|_| kind == Part::Attachment);
                if let Some((name, bytes)) = name.zip(crate::attach::bytes_of(block)) {
                    for (path, _) in links.iter().filter(|(_, n)| n == name) {
                        needs.files.push((path.clone(), bytes.clone()));
                    }
                }
            }
            Part::Upload => {
                if let Some(Some(upload)) = crate::prompt_uploads::named_upload(block)
                    && !ended(&proof.records)
                {
                    needs.uploads.push(upload);
                }
            }
            Part::Unknown => needs.unknown = true,
        }
    }
    needs.images = images.into_iter().collect();
    needs
}

/// Request-held images by id (#37284 at a088585e, F2): restored for a rerun; released once
/// a later link shows them held ([`Hub::proof_held`]).
pub(crate) fn proof_images(d: &Delivery) -> Vec<(String, Vec<u8>)> {
    proof_needs(d).images
}

/// Seq each copy saw all from, gen; `peer_snapshot/restore.rs`
pub(crate) type Since = HashMap<String, (u64, u64)>;

/// Whether `d`'s proof holds enough of its prompt's life for a restore: it ended, or its
/// session's copy of that generation saw every record since the proof's first. A gap (copy
/// replaced or gone) may hide the ending records.
///
/// With no copy of its generation left (`since` names none), it is this side's only record
/// and goes back (review of #37284 at 27f3761b, F1: held back, it was never restored or
/// resent). A journal holding it takes nothing (`proofs_past`), so nothing runs twice; a
/// machine that lost it re-queues it or settles its cut turn (`log_load.rs` `settle_restored`,
/// [`RERUN_ON_RESEND`]).
///
/// Never-[`cut`] proofs only (review of #37284 at 918d2403, F1: a cut one sent a canceled
/// prompt back without its removal).
pub(crate) fn whole(d: &Delivery, since: &Since) -> bool {
    let (Some(pin), Some(proof)) = (&d.pin, &d.proof) else { return false };
    let first = proof.records.first().and_then(seq);
    let kept = since.get(&pin.session).filter(|(generation, _)| *generation == pin.generation);
    let cut = cut(proof);
    let gone = kept.is_none() && !crate::hub::journal_restore::rules_of_27f3() && !cut;
    let seen = !cut && kept.is_some_and(|(_, since)| first.is_some_and(|f| *since <= f));
    !restarts(&proof.records) || gone || seen
}

/// Whether `proof` is known to miss a record: its copy saw all only from past its first
/// ([`Proof::since`]; `peer_snapshot.rs`). Kept on the proof, so it outlives the copy.
fn cut(proof: &Proof) -> bool {
    let first = proof.records.first().and_then(seq);
    !crate::hub::journal_restore::rules_of_918d() && first.is_some_and(|f| proof.since > f)
}

/// Whether waiting `d` ([`Step::Wait`]) is proven by nothing its link can settle (review of
/// #37284 at 27f3761b, F1): its journal (same generation) ends before the proof, which
/// [`restarts`] its work; no copy is kept (`since`, `Store::ahead`); it came on an earlier
/// link; no Stop holds it ([`held_by_stop`]); not [`cut`]. If the machine refused its restore
/// ([`whole`]), it is delivered again ([`unprove`], [`again_request`]), not left to lapse; a
/// machine holding it answers its first outcome, else runs it once.
pub(crate) fn unproven(
    d: &Delivery,
    link: (u64, u64),
    ends: &HashMap<String, (u64, u64)>,
    since: &Since,
) -> bool {
    let (Some(pin), Some(proof)) = (&d.pin, &d.proof) else { return false };
    let Some((generation, last)) = ends.get(&pin.session) else { return false };
    let through = proof.records.iter().filter_map(seq).max();
    let copy = since.get(&pin.session).is_some_and(|(g, _)| *g == pin.generation);
    // Earlier links only: a listing predates this link's own records.
    let later = link > proof.link
        || (proof.incarnation != incarnation() && !crate::hub::journal_restore::rules_of_4dcb());
    *generation == pin.generation
        && through.is_some_and(|t| t > *last)
        && restarts(&proof.records)
        && !copy
        && !cut(proof)
        && later
        && !held_by_stop(&proof.records, d.prompt_id())
}

/// Whether the last pause/resume record for `prompt` holds it. Rerunning it would defy its
/// Stop (move simulation, seed 480).
fn held_by_stop(records: &[Value], prompt: &str) -> bool {
    let holds =
        |r: &&Value| matches!(kind(r), "queue_paused" | "queue_resumed") && affects(r, prompt);
    records.iter().rev().find(holds).is_some_and(|r| kind(r) == "queue_paused")
}

/// Resend `d` unproven ([`unproven`]): its proof's history is gone; the resend reproves it.
pub(crate) fn unprove(d: &mut Delivery) {
    d.proof = None;
}

/// Records past each `peer` journal's end (`rows`: session, generation, `lastSeq`), per
/// [`whole`] proof, by session; sent whole or not at all (`restore.rs` `with_proofs`).
pub(crate) fn proofs_past(
    outbox: &Outbox,
    peer: &str,
    rows: &[(String, u64, u64)],
    since: &Since,
) -> HashMap<String, Vec<Vec<Value>>> {
    let mut out: HashMap<String, Vec<Vec<Value>>> = HashMap::new();
    for d in outbox.open_on_peers() {
        let (Some(pin), Some(proof)) = (&d.pin, &d.proof) else { continue };
        let row = rows.iter().find(|(s, g, _)| *s == pin.session && *g == pin.generation);
        let Some((_, _, last)) = row else { continue };
        if pin.peer != peer || !whole(&d, since) {
            continue;
        }
        let past: Vec<Value> =
            proof.records.iter().filter(|r| seq(r).is_some_and(|s| s > *last)).cloned().collect();
        if !past.is_empty() {
            out.entry(pin.session.clone()).or_default().push(past);
        }
    }
    out
}

/// Random id per owner start ([`step`]).
pub(crate) fn incarnation() -> String {
    #[cfg(test)]
    if let Some(id) = INCARNATION.with(|i| i.borrow().clone()) {
        return id;
    }
    static ID: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    ID.get_or_init(|| uuid::Uuid::new_v4().to_string()).clone()
}

#[cfg(test)]
thread_local! {
    /// Tests: this thread's owner start.
    pub(crate) static INCARNATION: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

/// Non-image attachments [`crate::attach::receive`] saved, with bytes (#37284 at 4dcbe192,
/// F4): restored before the `queued` record; released once a later link shows them held.
pub(crate) fn proof_files(d: &Delivery) -> Vec<(std::path::PathBuf, Vec<u8>)> {
    proof_needs(d).files
}

/// [`Hub::proof_held`]'s `_acpmux/attachments_held` ask for [`proof_needs`]; None: nothing.
/// Tests' rules at a088/4dcb/77f9 asked no image, nothing, no upload.
pub(crate) fn held_ask(
    d: &Delivery,
    (at_a088, at_4dcb, at_77f9): (bool, bool, bool),
) -> Option<Value> {
    let pin = d.pin.as_ref()?;
    let needs = proof_needs(d);
    let files: Vec<Value> = needs
        .files
        .iter()
        .map(|(path, bytes)| json!({"path": path, "sha256": crate::attach::sha256(bytes)}))
        .collect();
    let images: Vec<&String> =
        if at_a088 { Vec::new() } else { needs.images.iter().map(|(id, _)| id).collect() };
    let uploads: Vec<Value> = if at_77f9 {
        Vec::new()
    } else {
        needs.uploads.iter().map(|(id, name)| json!({"uploadId": id, "fileName": name})).collect()
    };
    if at_4dcb || (files.is_empty() && images.is_empty() && uploads.is_empty()) {
        return None;
    }
    Some(json!({"sessionId": pin.session, "files": files, "images": images, "uploads": uploads}))
}

/// Asks if a proof's files are held.
pub(crate) const ATTACHMENTS_HELD: &str = "_acpmux/attachments_held";

/// What a link's redelivery does with an open delivery ([`step`]).
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Step {
    /// Open past its bound: it fails, saying so.
    Lapse,
    /// Journal ends past the proof on a later link: check it ([`held`], [`checked`]).
    Check,
    /// Its machine holds its proof on a later link: closed, delivered.
    Release,
    /// Another history replaced the proof: fails.
    Lost,
    /// Its session is another generation there: it fails as stale.
    Stale,
    /// Proven, and not seen held yet: it stays open, and is not sent again.
    Wait,
    /// Not proven: delivered again.
    Again,
    /// No restore or journal holds its proof: [`unprove`] and deliver again.
    Unproven,
}

/// Redelivery's step for `d` on `link` at `now`; `ends`: session -> (generation, `lastSeq`).
pub(crate) fn step(
    d: &Delivery,
    now: u64,
    link: (u64, u64),
    ends: &HashMap<String, (u64, u64)>,
) -> Step {
    if d.open_lapsed(now) {
        return Step::Lapse;
    }
    let (Some(pin), Some(proof)) = (&d.pin, &d.proof) else { return Step::Again };
    // A proof nothing reruns whole from is unproven (#37284 at 07f76930, F2; a088585e, F2).
    let needs = proof_needs(d);
    let images: HashSet<String> = needs.images.into_iter().map(|(id, _)| id).collect();
    let rerun = if crate::hub::journal_restore::rules_of_a088() {
        rerunnable_at_a088(&proof.records)
    } else {
        // A block no rule names (at 77f91e5a, F1) is never taken as held.
        rerunnable(&proof.records, &images)
            && (!needs.unknown || crate::hub::journal_restore::rules_of_77f9())
    };
    if !rerun && !crate::hub::journal_restore::rules_of_07f7() {
        return Step::Again;
    }
    let through = proof.records.iter().filter_map(seq).max();
    // A link of this start after the proof's, or any link of a later start (F6).
    let later = link > proof.link
        || (proof.incarnation != incarnation() && !crate::hub::journal_restore::rules_of_4dcb());
    match ends.get(&pin.session) {
        Some((generation, _)) if *generation != pin.generation => Step::Stale,
        Some((_, last)) if later && through.is_some_and(|t| t <= *last) => Step::Check,
        _ => Step::Wait,
    }
}

/// [`step`] on a link whose restores read `since` (`Store::ahead`): a delivery it leaves
/// waiting that is [`unproven`] is [`Step::Unproven`]. `old`: 27f3761b's rules, which left it
/// waiting (review of #37284 at 27f3761b, F1).
pub(crate) fn step_after_restore(
    d: &Delivery,
    (now, link): (u64, (u64, u64)),
    (ends, since): (&HashMap<String, (u64, u64)>, &Since),
    old: bool,
) -> Step {
    match step(d, now, link, ends) {
        Step::Wait if !old && unproven(d, link, ends, since) => Step::Unproven,
        step => step,
    }
}

/// Wait before the second resend; later waits double ([`resend_due`]).
pub(crate) const RESEND_FIRST_MS: u64 = 60_000;

/// Resend cap: doubling from [`RESEND_FIRST_MS`], the last is ~23 days in, inside
/// `outbox::OPEN_ON_PEER_FOR_MS` (30 days), not one per peer link.
pub(crate) const MAX_RESENDS: u32 = 16;

/// Whether `d` may be resent at `now`: first at once, then after doubling waits (1 min, 2,
/// 4, ...), none past [`MAX_RESENDS`]. Held back it stays open: its proof may release it, its
/// lapse fail it, a later link resend it. The backoff stops a peer relinking every few minutes
/// under load from resending once per link (2026-11-23, loaded host: 38 sends of one prompt
/// id, 102,825 cross-host sends in 3 h, 78% resends).
pub(crate) fn resend_due(d: &Delivery, now: u64) -> bool {
    match d.resends {
        0 => true,
        n if n >= MAX_RESENDS => false,
        n => now >= d.resent_at.saturating_add(RESEND_FIRST_MS << (n - 1).min(40)),
    }
}

/// Records a resend of open delivery `d` at `now` ([`resend_due`]).
pub(crate) fn note_resend(d: &mut Delivery, now: u64) {
    d.resends = d.resends.saturating_add(1);
    d.resent_at = now;
}

/// Claims and records a resend of `d` if open on its peer and [`resend_due`]; recorded first
/// so concurrent redeliveries send once.
pub(crate) fn claim_resend(d: &mut Delivery, now: u64) -> bool {
    let due = d.open_on_peer && resend_due(d, now);
    if due {
        note_resend(d, now);
    }
    due
}

/// [`Step::Check`]'s result: all held (as `journal_restore` compares), another history, or wait.
pub(crate) fn checked(held: Option<bool>) -> Step {
    match held {
        Some(true) => Step::Release,
        Some(false) => Step::Lost,
        None => Step::Wait,
    }
}

/// Whether `found`, at `record`'s seq, is `record`.
pub(crate) fn same_record(record: &Value, found: Option<&Value>) -> bool {
    found.is_some_and(|f| {
        seq(f) == seq(record) && f.get("at") == record.get("at") && kind(f) == kind(record)
    })
}

/// Error: machine has another history there.
pub(crate) const LOST: &str = "the peer took this message, but its machine came back on an \
     older disk and wrote other records where it was; it may have run, and is not run again";

/// Error: session is another generation now.
pub(crate) const STALE: &str = "the peer took this message, but its session there was purged \
     and made again since; it is not sent to the new one";

/// Closes `d`, proven and held by its machine: delivered, and its proof goes.
pub(crate) fn release(d: &mut Delivery) {
    d.open_on_peer = false;
    d.proof = None;
}

/// Whether unproven `d` is done on its peer: answered a duplicate with a final outcome. Its
/// prompt went into a turn named by no record of its id (digest, joined or steered turn:
/// `prompt_ledger.rs`), so [`take_proof`] never finds one. It was resent every link for 30
/// days (cosmic-gray, 2026-11-22: 3,696 such deliveries, one sent 1,152 times in 215 h). A
/// resend runs nothing (`Delivery::open_on_peer`), so it closes, delivered.
pub(crate) fn done_on_peer(d: &Delivery) -> bool {
    d.proof.is_none() && d.accepted.as_ref().is_some_and(final_duplicate)
}

pub(crate) fn final_duplicate(answer: &Value) -> bool {
    let mux = answer.pointer("/_meta/acpmux");
    let flag = |v: Option<&Value>| v == Some(&Value::Bool(true));
    if !flag(answer.get("duplicate")) && !flag(mux.and_then(|m| m.get("duplicate"))) {
        return false;
    }
    match mux.and_then(|m| m.get("status")).and_then(Value::as_str) {
        Some(status) => matches!(status, "completed" | "cancelled" | "withdrawn" | "failed"),
        // An inbox answer names no status: its stop reason is the turn's end.
        None => answer.get("stopReason").and_then(Value::as_str).is_some_and(|r| !r.is_empty()),
    }
}

/// What a delivery again was answered.
pub(crate) enum Again {
    /// Taken (run now, or answered with its first outcome).
    Taken(Value),
    /// Refused for good: the session is gone there, or is another generation of it.
    Refused(String),
    /// Not answered (the link, a timeout): tried on the next link.
    Unknown,
}

/// Apply `again` to `d`: open until its proof is held, or failed; true if settled.
pub(crate) fn after_again(d: &mut Delivery, again: Again) -> bool {
    match again {
        Again::Taken(answer) => {
            d.accepted = Some(answer);
            if done_on_peer(d) {
                release(d);
                return true;
            }
            false
        }
        Again::Refused(error) => {
            d.fail_open(error);
            true
        }
        Again::Unknown => false,
    }
}

impl Hub {
    /// Whether the journal on `link` holds all of `proof`; None if unread.
    pub(crate) async fn proof_held(&self, d: &Delivery, link: (u64, u64)) -> Option<bool> {
        let (pin, proof) = (d.pin.as_ref()?, d.proof.as_ref()?);
        let peer = self.peer(&pin.peer).filter(|p| (p.generation, p.link_epoch()) == link)?;
        for record in &proof.records {
            let at = seq(record)?;
            let params = json!({"sessionId": pin.session, "afterSeq": at - 1, "limit": 1});
            let page =
                peer.request_on(crate::rpc::method::MUX_EVENTS, params, Some(link.1)).await.ok()?;
            let events = page.get("events").and_then(Value::as_array)?;
            if !same_record(record, events.first()) {
                return Some(false);
            }
        }
        // And the files its prompt was saved as, by their hashes (F4), its images (review of
        // #37284 at a088585e, F2) and its uploads, which only the machine holds (at 77f91e5a,
        // F1): until then it waits, its bytes kept, and lapses visibly.
        let rules = (self.at_a088(), self.at_4dcb(), self.at_77f9());
        if let Some(params) = held_ask(d, rules) {
            let held = peer.request_on(ATTACHMENTS_HELD, params, Some(link.1)).await.ok()?;
            if held.get("held") != Some(&Value::Bool(true)) {
                return None;
            }
        }
        Some(true)
    }

    /// Whether peer `peer` is on link `link` (its instance and link epoch) still.
    pub(crate) fn peer_on_link(&self, peer: &str, link: (u64, u64)) -> bool {
        self.peer(peer).is_some_and(|p| (p.generation, p.link_epoch()) == link)
    }

    /// `peer`'s copy of `session`/`generation` wrote `records` of `link` (the write's, #37284 at
    /// 98b4575a, F4); pinned deliveries take them as proof. Runs on the copies' thread
    /// (`peer_snapshot.rs`). Answers whether the proofs are on disk.
    pub(crate) fn proof_written(
        &self,
        peer: &str,
        session: &str,
        (generation, link): (u64, (u64, u64)),
        records: &[Value],
        since: u64,
    ) -> bool {
        let pinned = (peer, session, generation);
        for path in take_written(&self.outbox, pinned, records, (link, since)) {
            // 4dcbe192's rules only: the bytes went at the proof.
            let _ = std::fs::remove_file(path);
        }
        // Unsaved records stay untold (`peer_snapshot.rs` `write_one`).
        self.at_a088() || self.outbox.saved_now()
    }
}

/// [`Hub::proof_written`] on `outbox`: `pinned` deliveries take their prompts' records as
/// proof and `since` ([`cut`]); answers kept files, held until release ([`proof_files`]).
pub(crate) fn take_written(
    outbox: &Outbox,
    pinned: (&str, &str, u64),
    records: &[Value],
    (link, since): ((u64, u64), u64),
) -> Vec<std::path::PathBuf> {
    let prompts: HashSet<&str> = records.iter().filter_map(prompt_of).collect();
    let old = crate::hub::journal_restore::rules_of_918d();
    let keeps = |d: &Delivery| d.proof.as_ref().is_some_and(|p| p.since < since);
    let mut files = Vec::new();
    for d in outbox.pinned_to(pinned) {
        if d.proof.is_none() && !prompts.contains(d.prompt_id()) {
            continue;
        }
        if !take_proof(&mut d.clone(), records, link) && (old || !keeps(&d)) {
            continue;
        }
        // 4dcbe192 let the bytes go at the proof (F4); they go now only at its release.
        let at_4dcb = crate::hub::journal_restore::rules_of_4dcb();
        if at_4dcb {
            files.extend(outbox.attachments_path(&d));
        }
        outbox.update(&d.id, |d| {
            take_proof(d, records, link);
            if let Some(proof) = d.proof.as_mut().filter(|_| !old) {
                proof.since = proof.since.max(since);
            }
            if at_4dcb {
                crate::attach::strip(&mut d.request);
            }
        });
    }
    files
}
