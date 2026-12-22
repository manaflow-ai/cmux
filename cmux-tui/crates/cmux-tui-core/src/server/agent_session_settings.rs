//! The attached chat's settings: its model, mode and config options (`agent-session-settings-v1`)
//! and its acpmux policy (`agent-session-set-policy`).
//!
//! # Policy: the person's proof, never the caller's word (cmux#86971)
//!
//! This daemon reaches acpmux over its unix socket and is never the person there, so acpmux
//! refuses every widening this daemon sends on its own (`hub/person.rs`). A client of this
//! daemon (another process on the host, a teammate's proxied link, anything that can reach the
//! socket) can put whatever it likes in its request: `require_person_key`, a `person_instance`
//! read from `_acpmux/status`, a permission mode. None of those is a proof, and this daemon never
//! counts one: a chat it starts on an SSH host stays in policy `ask` and an asking mode
//! (`agent_session_start.rs`). The one thing that widens such a chat is acpmux's own policy grant
//! (`hub/person/policy_grant.rs`): HMAC-SHA256 with the person key, which only the person's app
//! holds (acpmux keeps it in memory, not dumpable, and never answers it), over a nonce acpmux
//! issued for this one chat on this one daemon run. This verb only carries that exchange:
//!
//! - Without a proof, acpmux refuses a raise with a challenge `{sessionId, personInstance,
//!   nonce}`; the verb answers `{applied: false, challenge}`, and only for a challenge that names
//!   the attached chat, so the app proves exactly this chat (never one a reply names instead).
//! - With `policy_nonce` and `person_policy`, they go to acpmux as `_meta.acpmux.policyNonce`
//!   and `personPolicy`, and acpmux decides: a proof made with another key, for another chat,
//!   policy, run or nonce, or sent twice, counts for nothing and the raise stays refused.
//! - A teammate's or a read-only attachment never sets a policy, a narrowing included.
//!
//! The app makes a proof only after the person authenticated on that Mac and granted Full access
//! to that machine's current daemon run (`AcpmuxRemotePersonKeys`), so a remote chat's full
//! access always traces to local consent that a client of this daemon cannot forge.

use super::*;

/// `_meta.acpmux` fields of a proved raise and the refusal's challenge (acpmux `policy_grant.rs`).
const NONCE_FIELD: &str = "policyNonce";
const PROOF_FIELD: &str = "personPolicy";
const CHALLENGE_FIELD: &str = "personPolicyChallenge";
/// The policies the verb names (acpmux `PermissionPolicy`, without its `yolo` alias).
const POLICIES: [&str; 5] = ["ask", "deny-all", "approve-reads", "approve-edits", "approve-all"];
/// The longest daemon run id a challenge may name.
const MAX_INSTANCE_BYTES: usize = 128;

/// `agent-session-set-model`: the model the attached chat uses from its next turn.
#[derive(Deserialize)]
pub(super) struct SetModelParams {
    pub(super) surface: SurfaceId,
    pub(super) model_id: String,
}

/// `agent-session-set-mode`: one of the modes the attached chat's agent reported.
#[derive(Deserialize)]
pub(super) struct SetModeParams {
    pub(super) surface: SurfaceId,
    pub(super) mode_id: String,
}

/// `agent-session-set-config`: one value of a config option the attached chat's agent reported.
#[derive(Deserialize)]
pub(super) struct SetConfigParams {
    pub(super) surface: SurfaceId,
    pub(super) config_id: String,
    pub(super) value: String,
}

/// `agent-session-set-policy`: the attached chat's acpmux policy, with the person's proof of a
/// raise when there is one (module docs).
#[derive(Deserialize)]
pub(super) struct SetPolicyParams {
    pub(super) surface: SurfaceId,
    policy: String,
    #[serde(default)]
    policy_nonce: Option<String>,
    #[serde(default)]
    person_policy: Option<String>,
}

/// One setting (`session/set_model`, `session/set_mode` or `session/set_config_option`) on the
/// attached session: `params` beside the pinned `sessionId`, sent only when its ids are `valid`.
pub(super) fn setting(
    attachment: &Attachment,
    valid: bool,
    method: &str,
    mut params: Value,
) -> Result<Value, Refused> {
    if !valid {
        return Err(Refusal::BadRequest.into());
    }
    params.insert("sessionId", json!(attachment.session));
    attachment.link.call(method, attachment.stamp(params), CALL_TIMEOUT).map_err(Refused::of_link)
}

/// `agent-session-set-policy` on the attached session (module docs): `{applied: true}` when
/// acpmux took it, `{applied: false, challenge}` when it asks the person's proof for this chat.
pub(super) fn set_policy(
    attachment: &Attachment,
    params: SetPolicyParams,
) -> Result<Value, Refused> {
    let SetPolicyParams { policy, policy_nonce, person_policy, .. } = params;
    let proof = match (policy_nonce, person_policy) {
        (None, None) => None,
        (Some(nonce), Some(proof)) if is_hex64(&nonce) && is_hex64(&proof) => Some((nonce, proof)),
        _ => return Err(Refusal::BadRequest.into()),
    };
    if !POLICIES.contains(&policy.as_str()) {
        return Err(Refusal::BadRequest.into());
    }
    let mut request = json!({"sessionId": attachment.session, "policy": policy});
    if let Some((nonce, proof)) = proof {
        request["_meta"] = json!({"acpmux": {NONCE_FIELD: nonce, PROOF_FIELD: proof}});
    }
    match attachment.link.call("_acpmux/set_policy", attachment.stamp(request), CALL_TIMEOUT) {
        Ok(_) => Ok(json!({"applied": true})),
        Err(LinkError::Rpc(message, data)) => match challenge(&data, &attachment.session) {
            Some(challenge) => Ok(json!({"applied": false, "challenge": challenge})),
            None => Err(Refused::of_link(LinkError::Rpc(message, data))),
        },
        Err(error) => Err(Refused::of_link(error)),
    }
}

/// The challenge in acpmux's refusal `data`, only when it names `session` and is well formed.
fn challenge(data: &Value, session: &str) -> Option<Value> {
    let challenge = data.get(CHALLENGE_FIELD)?;
    let instance = challenge.get("personInstance").and_then(Value::as_str)?;
    let nonce = challenge.get("nonce").and_then(Value::as_str)?;
    let named = challenge.get("sessionId").and_then(Value::as_str)?;
    let instance_ok = (1..=MAX_INSTANCE_BYTES).contains(&instance.len())
        && instance.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
    (named == session && instance_ok && is_hex64(nonce))
        .then(|| json!({"sessionId": named, "personInstance": instance, "nonce": nonce}))
}

#[cfg(test)]
#[path = "agent_session_settings_tests.rs"]
mod tests;
