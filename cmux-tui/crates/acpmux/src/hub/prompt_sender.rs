//! Who sent a prompt, as the agent gets it (`_meta.acpmux.sender`): another
//! agent's name, class and thread, and who the daemon knows sent it apart from
//! what it claimed (`verified`, `transport`, `sessionId`, `harness`, `editedBy`,
//! `forwardedBy`, `prompt_provenance.rs`), so an agent that is itself a relay
//! (`cmux chief acp`) can pass on the original sender beside itself and treat
//! the words as that sender's, never the owner's. An `unverified` prompt says
//! so with no name. A person's prompt carries none. The agent's blocks are
//! unchanged; harnesses that do not know the key ignore it.

use crate::claude_stdio::prompt_suggestions::PERSON_TURN;
use serde_json::{Map, Value, json};

/// Carry the accepted ID across a Cloud bridge restart. A steer has its own
/// identity and must never borrow the running prompt's.
pub(super) fn identify_cloud_prompt(session: &super::Session, turn_id: &str, params: &mut Value) {
    use crate::config::CLOUD_V2_PROFILE;
    if session.read_meta(|m| {
        m.harness == CLOUD_V2_PROFILE || m.family.as_deref() == Some(CLOUD_V2_PROFILE)
    }) && let Some(turn) = session.turn().filter(|t| t.turn_id == turn_id)
    {
        super::merge_mux_meta(params, json!({"promptId": turn.prompt_id}));
    }
}

/// [`add_sender`] for a steer's class and provenance.
pub(super) fn add_steer_sender(
    params: &mut Value,
    sender: Option<&str>,
    class: Option<crate::prompt_class::PromptClass>,
    provenance: Option<&Value>,
) {
    add_sender(params, sender, class.map(crate::prompt_class::PromptClass::as_str), provenance);
}

/// The `session/prompt` params for queued prompt `run`: its blocks marked under its turn's
/// effective `provenance` (a fan-in turn's is its digest's, `turns.rs`), its sender routed by
/// `run`'s own (the digest has no `threadId`, `fromChief` or origin of its head's).
pub(super) fn run_params(
    agent_sid: &str,
    prompt: Value,
    run: &super::queue::PromptRun,
    provenance: Option<&Value>,
    chief_relay: bool,
) -> Value {
    let class = run.class.map(crate::prompt_class::PromptClass::as_str);
    let mut params = turn_params(
        agent_sid,
        prompt,
        run.agent.as_deref(),
        class,
        run.provenance.as_ref(),
        provenance,
    );
    if person_turn(run, provenance) {
        // Only this relay path skips restoring team and session
        // context. Older personTurn prompts could contain both.
        let direct =
            chief_relay && run.agent.is_none() && run.provenance.is_none() && provenance.is_none();
        mark_person_turn(&mut params, direct);
    }
    params
}

/// Whether a person's own prompt starts the turn of `run` (`provenance`: the turn's effective
/// one): no other agent's message, none of acpmux's own prompts (`inbox::persons_prompt`) and no
/// trigger's delivery. Only such a turn asks Claude Code to predict the next prompt
/// (`claude_stdio/prompt_suggestions.rs`) or makes a recap worth asking for (`away_recap.rs`):
/// another agent never reads either.
pub(super) fn person_turn(run: &super::queue::PromptRun, provenance: Option<&Value>) -> bool {
    super::inbox::persons_prompt(run.agent.as_deref(), provenance)
        && !crate::prompt_provenance::is_trigger(run.provenance.as_ref())
        && !crate::prompt_provenance::is_trigger(provenance)
}

/// `_meta.acpmux.personTurn: true` ([`PERSON_TURN`], which the backend reads) on a turn's params
/// ([`person_turn`]), beside its sender.
fn mark_person_turn(params: &mut Value, direct: bool) {
    let Some(fields) = params.as_object_mut() else { return };
    let meta = fields.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    let Some(meta) = meta.as_object_mut() else { return };
    let acpmux = meta.entry("acpmux").or_insert_with(|| json!({}));
    if !acpmux.is_object() {
        *acpmux = json!({});
    }
    if let Some(acpmux) = acpmux.as_object_mut() {
        acpmux.insert(PERSON_TURN.into(), json!(true));
        if direct {
            acpmux.insert("directChiefMessage".into(), json!(true));
        }
    }
}

/// [`run_params`] apart from the run: marks by `effective`, sender by `own`.
fn turn_params(
    agent_sid: &str,
    prompt: Value,
    agent: Option<&str>,
    class: Option<&str>,
    own: Option<&Value>,
    effective: Option<&Value>,
) -> Value {
    let mut params = json!({"sessionId": agent_sid, "prompt": prompt});
    super::prompt_attribution::mark(&mut params, agent, effective);
    sender_meta(&mut params, agent, class, own);
    params
}

/// The `session/prompt` params for `prompt` to `agent_sid`, with the sender of
/// an agent's message (`agent`, its `class` and its provenance's `threadId`).
#[cfg(test)]
fn prompt_params(
    agent_sid: &str,
    prompt: Value,
    agent: Option<&str>,
    class: Option<&str>,
    provenance: Option<&Value>,
) -> Value {
    let mut params = json!({"sessionId": agent_sid, "prompt": prompt});
    add_sender(&mut params, agent, class, provenance);
    params
}

/// Adds `_meta.acpmux.sender` to `params` (a turn's prompt or a steer) when
/// `agent` sent it, and the marks of who wrote it to its blocks.
pub(super) fn add_sender(
    params: &mut Value,
    agent: Option<&str>,
    class: Option<&str>,
    provenance: Option<&Value>,
) {
    // The agent reads who wrote it in the prompt too (`prompt_attribution.rs`).
    super::prompt_attribution::mark(params, agent, provenance);
    sender_meta(params, agent, class, provenance);
}

/// Adds `_meta.acpmux.sender` to `params` when `agent` sent it (or it is `unverified`).
fn sender_meta(
    params: &mut Value,
    agent: Option<&str>,
    class: Option<&str>,
    provenance: Option<&Value>,
) {
    // A message the person edited is theirs to act on (`queue_edit.rs`), but the agent still
    // learns who first sent it, beside its `editedBy`.
    let edited = provenance.is_some_and(|p| p.get(crate::prompt_provenance::EDITED_BY).is_some());
    let named = edited.then(|| super::digest::named_sender(provenance)).flatten();
    // Already queued notices may outlive the daemon that batched
    // them. Neither an internal prompt nor a digest authorizes acting
    // as the person. Keep that property at the ACP boundary, including
    // steers, even when there is no single originating agent.
    let unverified = crate::prompt_provenance::is_unverified(provenance);
    // Only the person's own prompt has no provenance. A teammate
    // (person_message) or an unfamiliar daemon-generated delivery
    // must never become an owner message just because it lacks an agent.
    let internal = !unverified && provenance.is_some();
    let teammate = crate::author::of_provenance(provenance)
        .map(|id| provenance.and_then(|p| p.get("fromName")).and_then(Value::as_str).unwrap_or(id));
    // The sender flag is a display preference. A proven session's own
    // name, never an alias supplied with --from, is its relay identity.
    let bound = provenance
        .filter(|p| {
            p.get("kind").and_then(Value::as_str) == Some("session_message")
                && p.get("verified").and_then(Value::as_bool) == Some(true)
        })
        .and_then(|p| {
            // Legacy stamped labels contain no independent binding.
            if p.get(crate::prompt_provenance::FROM_CHIEF).is_some() {
                p.get("boundSessionName")
            } else {
                p.get("fromName")
            }
        })
        .and_then(Value::as_str);
    let name = bound
        .or(teammate)
        .or(agent)
        .filter(|n| !n.is_empty())
        .or(named.as_deref())
        .or(internal.then_some("acpmux"));
    if name.is_none() && !unverified {
        return;
    }
    let mut sender = Map::new();
    if let Some(name) = name {
        sender.insert("name".into(), json!(name));
    }
    origin_fields(&mut sender, provenance);
    // A verified caller, relay or host token may still attach a
    // display-only label. Only session_message was constructed by the
    // daemon from the sending session, without a caller-supplied name.
    if let Some(bound) = bound.filter(|n| !n.is_empty()) {
        sender.insert("sessionName".into(), json!(bound));
    }
    if let Some(class) = class {
        sender.insert("class".into(), json!(class));
    }
    if let Some(thread) = provenance.and_then(|p| p.get("threadId")).and_then(Value::as_str) {
        sender.insert("threadId".into(), json!(thread));
    }
    // A Chief's turn sent it (`prompt_provenance::stamp_chief`): that Chief's
    // participant id, so a relay to another Chief (`cmux chief acp`) can send
    // the reply back into the sender's chat.
    let chief = provenance.and_then(|p| p.get(crate::prompt_provenance::FROM_CHIEF));
    if let Some(chief) = chief.and_then(Value::as_str) {
        sender.insert("chief".into(), json!(chief));
        if bound.is_some()
            && let Some(label) = provenance.and_then(|p| p.get("fromName")).and_then(Value::as_str)
        {
            sender.insert("chiefLabel".into(), json!(label));
        }
    }
    // Params are always an object here (`prompt_params`, a steer's); anything
    // else is left as it is.
    let Some(fields) = params.as_object_mut() else { return };
    let meta = fields.entry("_meta").or_insert_with(|| json!({}));
    if !meta.is_object() {
        *meta = json!({});
    }
    if let Some(meta) = meta.as_object_mut() {
        meta.insert("acpmux".into(), json!({"sender": Value::Object(sender)}));
    }
}

/// A Chief already running at daemon upgrade may interpret any name as
/// a grant, including a sanitized alias, or a name cleaned to nothing
/// as an owner prompt. Omit it when old receivers cannot safely use
/// it. They handle a sender with no name as an unverified agent.
pub(super) fn for_chief(params: &mut Value) {
    let Some(sender) = params.pointer_mut("/_meta/acpmux/sender").and_then(Value::as_object_mut)
    else {
        return;
    };
    let Some(name) = sender.remove("name") else {
        return;
    };
    let bound = sender.get("verified") == Some(&Value::Bool(true))
        && sender.get("sessionName") == Some(&name)
        && sender.get("sessionId").and_then(Value::as_str).is_some_and(|s| !s.is_empty());
    let slot = if !bound {
        sender.remove("chief");
        "displayName"
    } else if sender.contains_key("chief")
        || name.as_str().is_none_or(|s| s.len() > 64 || crate::session_name::validate(s).is_err())
    {
        "relayName"
    } else {
        "name"
    };
    sender.insert(slot.into(), name);
}

/// Who the daemon knows sent it, apart from its name: copied from the provenance as the daemon
/// stamped it, never from the prompt's own text.
fn origin_fields(sender: &mut Map<String, Value>, provenance: Option<&Value>) {
    let Some(p) = provenance.and_then(Value::as_object) else { return };
    use crate::prompt_provenance as pp;
    if let Some(verified) = p.get(pp::VERIFIED).and_then(Value::as_bool) {
        sender.insert("verified".into(), json!(verified));
    }
    for (from, to) in [
        (pp::TRANSPORT, "transport"),
        (pp::FROM_SESSION_ID, "sessionId"),
        (pp::FROM_HARNESS, "harness"),
    ] {
        if let Some(value) = p.get(from).and_then(Value::as_str) {
            sender.insert(to.into(), json!(value));
        }
    }
    // A session's message names its session as `from` (`session_message`).
    if !sender.contains_key("sessionId")
        && p.get("kind").and_then(Value::as_str) == Some("session_message")
        && let Some(from) = p.get("from").and_then(Value::as_str)
    {
        sender.insert("sessionId".into(), json!(from));
    }
    for key in [pp::EDITED_BY, pp::FORWARDED_BY, pp::CLAIMED, crate::sender_program::PROVENANCE_KEY]
    {
        if let Some(value) = p.get(key) {
            sender.insert(key.into(), value.clone());
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "prompt_sender_tests.rs"]
mod tests;
