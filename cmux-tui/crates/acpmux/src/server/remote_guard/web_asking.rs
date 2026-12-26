//! Part of `remote_guard.rs`: what a Web connection may never do (`web_only`), the asking mode
//! and policy its chats start and settle in (`web_starts_asking`, `settle_web_session_mode`),
//! and what follows a request that ran (`after`).

use super::hint::MODE_REFUSED;
use super::{
    POLICY_REFUSED, asking_modes, control_of, is_cloud_mobile, mode_asks, refused, vm_boundary,
};
use crate::no_panic::JsonExt;
use crate::rpc::{RpcError, method};
use serde_json::Value;
use std::path::Path;

/// After a request ran: every reply to a non-unix connection is redacted
/// (only the unix socket reads a token back), and a mode or option set
/// re-checks the session's Web control (a set from the unix socket or the
/// local app to an asking mode restores it; any set that leaves the table
/// ends it).
pub(in crate::server) fn after(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    m: &str,
    key: Option<&str>,
    reply: &mut Result<Value, RpcError>,
) {
    // A set from the unix socket or the local app to an asking mode clears
    // the sticky flag; any write that leaves the table set it already
    // (`Hub::write_mode_state`).
    if matches!(m, method::SESSION_SET_MODE | method::SESSION_SET_CONFIG_OPTION)
        && !origin.web_class()
        && reply.is_ok()
        && let Some(s) = key.and_then(|k| hub.resolve(k).ok())
    {
        hub.restore_web_control(&s);
    }
    if origin != super::Origin::Local
        && let Ok(v) = reply
    {
        super::redact::redact_for_remote(m, v);
        if origin == super::Origin::Peer {
            super::redact::hide_peers_from_peer(v);
        }
    }
}

/// A new Web session in a mode that does not ask is moved to its family's
/// asking default; a family with none (unknown) is ended and refused. `peer`:
/// an enrolled peer of this host started it ([`settles_as_peer`]).
pub(in crate::server) async fn settle_web_session_mode(
    hub: &std::sync::Arc<crate::hub::Hub>,
    s: &std::sync::Arc<crate::hub::Session>,
    peer: bool,
    cloud_mobile: bool,
) -> Result<(), RpcError> {
    // The Codex bridge takes any mode from an authenticated Web connection
    // (`any_mode_for_web`), but a session the Web STARTS begins in a mode
    // that asks before every change (`BRIDGE_ASKING_MODES`), never in the
    // bridge's own default (`agent`: edits and commands without asking);
    // one an enrolled peer starts under deny-all, in the policy's `read-only`
    // (`hub/policy_mode.rs` `bridge_settle_modes`), whose sandbox refuses
    // every write.
    if !cloud_mobile && hub.any_mode_for_web(&s.meta()) {
        let settled = hub.bridge_settle_modes(s, peer).await;
        let asks = |m: &crate::store::SessionMeta| {
            crate::web_modes::mode_of(m).is_some_and(|mode| settled.contains(&mode))
        };
        // Already in the start mode: nothing to move. A chat at its owner's VM boundary is
        // offered full access first and an asking mode after it, tried in that order, so a
        // refused full access (`sessions.allowFullAccess` off meanwhile) still settles it.
        let first = settled.first().cloned();
        if first.is_some() && crate::web_modes::mode_of(&s.meta()) == first {
            return Ok(());
        }
        for start in &settled {
            if hub.set_mode(s, start).await.is_ok()
                && crate::web_modes::mode_of(&s.meta()).as_deref() == Some(start.as_str())
            {
                hub.restore_web_control(s);
                return Ok(());
            }
        }
        if asks(&s.meta()) {
            return Ok(());
        }
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    }
    if vm_boundary::settle_skips(hub, s, peer, cloud_mobile).await
        || mode_asks(hub, &s.meta(), cloud_mobile).await
    {
        return Ok(());
    }
    let modes_of = hub.trusted_mode_family(&s.meta());
    let Some(default) = asking_modes(hub, &modes_of).await.into_iter().next() else {
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    };
    if hub.set_mode(s, &default).await.is_err() || !mode_asks(hub, &s.meta(), cloud_mobile).await {
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    }
    // The daemon's own move to the asking default clears the flag its
    // starting mode set.
    hub.restore_web_control(s);
    Ok(())
}

/// Whether a connection is an enrolled peer of this host for
/// [`settle_web_session_mode`]: another acpmux that presented this launch's
/// peer token (`peer_auth.rs`), for itself, not forwarding for a Web client
/// (`via: web`). A paired device, the Web and an unknown origin are not.
pub(in crate::server) fn settles_as_peer(
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
) -> bool {
    auth.peer_daemon() && control_of(origin, auth, params) == crate::hub::Control::Peer
}

fn no_reviewed_asking_mode() -> RpcError {
    RpcError::invalid_params(
        "this harness has no reviewed asking mode for a remote WebSocket connection",
    )
    .with_data(serde_json::json!({"reason": "remote.mode_not_asking"}))
}

/// What a Web (remote-origin) connection may never do; LocalApp and the
/// unix socket may. The daemon cannot see user gestures: for LocalApp the
/// native relay enforces a fresh gesture before it sends a policy that
/// skips asking. `policy_proved`: a policy raise the person proved for this
/// one chat (`hub/person/policy_grant.rs`), whoever relays it.
pub(super) fn web_only(
    m: &str,
    params: &Value,
    peer: bool,
    policy_proved: bool,
) -> Result<(), RpcError> {
    let refused = |what: &str| {
        RpcError::invalid_params(format!(
            "{what} is accepted only from the local app or the unix socket, never from a remote WebSocket connection"
        ))
    };
    let because =
        |what: &str, reason: &str| refused(what).with_data(serde_json::json!({"reason": reason}));
    // Absent: nothing is set. Present: one of the asking policies, exactly
    // (`ask`, `deny-all`; the person rule's list, `hub/person.rs`).
    let policy_ok = crate::hub::person::asking_policy_value;
    let policy_refused =
        || because("a permission policy other than ask or deny-all", POLICY_REFUSED);
    if m == method::SESSION_NEW
        && crate::web_modes::MODE_FIELDS.iter().any(|f| {
            params.get(*f).is_some() || params.pointer(&format!("/_meta/acpmux/{f}")).is_some()
        })
    {
        return Err(because("a mode at session start", MODE_REFUSED));
    }
    // Defaults and preset writes: only the fields known not to shape what
    // runs without asking (no `mode`, `env`, `args`, unknown fields).
    let set_keys: &[&str] = match m {
        method::MUX_DEFAULTS => &["model", "effort", "policy", "prefer"],
        method::MUX_PRESETS => &["harness", "model", "effort", "policy", "description"],
        _ => &["*"],
    };
    if set_keys != ["*"]
        && let Some(set) = params.get("set").and_then(Value::as_object)
        && set.keys().any(|k| !set_keys.contains(&k.as_str()))
    {
        return Err(refused("this defaults or preset field"));
    }
    if m == method::MUX_WARM
        && params
            .as_object()
            .is_some_and(|o| o.keys().any(|k| !matches!(k.as_str(), "sessionIds" | "limit")))
    {
        return Err(refused("this warm field"));
    }
    match m {
        // A proven peer (`Control::Peer`: the owner's own daemon, by the peer token
        // or a `client` pairing) starts a session with any policy, as the same user
        // would over ssh: "acpmux is too belt and suspenders there" (Leo). Its
        // modes, rules, defaults and presets keep the rules below.
        method::SESSION_NEW if peer => Ok(()),
        method::SESSION_NEW
            if !policy_ok(params.get("policy"))
                || !policy_ok(params.pointer("/_meta/acpmux/policy")) =>
        {
            Err(policy_refused())
        }
        method::MUX_SET_POLICY if policy_proved => Ok(()),
        method::MUX_SET_POLICY | "_acpmux/set_default_policy"
            if !policy_ok(params.get("policy")) =>
        {
            Err(policy_refused())
        }
        method::MUX_DEFAULTS | method::MUX_PRESETS if !policy_ok(params.pointer("/set/policy")) => {
            Err(policy_refused())
        }
        method::MUX_SET_RULES
            if !crate::hub::person::rules_cannot_auto_approve(params.get("rules")) =>
        {
            Err(refused("a permission rule that could auto-approve"))
        }
        "_acpmux/directories" => Err(RpcError::method_not_found(
            "_acpmux/directories (not served to a remote WebSocket connection)",
        )),
        _ => Ok(()),
    }
}

fn asking_policy(p: crate::config::PermissionPolicy) -> bool {
    matches!(p, crate::config::PermissionPolicy::Ask | crate::config::PermissionPolicy::DenyAll)
}

/// What a Web request starts from must ask:
/// - session/new with no policy runs with `ask`, never the daemon default or
///   a preset's or a family default's policy (an explicit policy wins over
///   both in `new_session`);
/// - fork, load, resume and a handoff are REFUSED (not downgraded) when the
///   source session's effective policy skips asking or its mode is a known
///   permissive one: a downgrade could not reach a mode held inside the
///   harness, which a fork copies.
///
/// `owner` ([`owner_control`]): neither holds. Its new chat starts in the harness and policy it
/// names, and its fork keeps the chat's mode.
#[allow(clippy::too_many_arguments)]
pub(in crate::server) async fn web_starts_asking(
    hub: &std::sync::Arc<crate::hub::Hub>,
    control: crate::hub::Control,
    owner: bool,
    vm_boundary: bool,
    device: Option<&str>,
    m: &str,
    params: &mut Value,
) -> Result<(), RpcError> {
    // A remote chain never resumes a local harness session (REMOTE-FLOOR v3).
    let web = control == crate::hub::Control::Web;
    let cloud_mobile = web && is_cloud_mobile(params);
    // VM boundary peer (`hub/vm_boundary.rs`): stays without forced `ask` and starts approve-all.
    let vm_host_peer = owner
        && hub.allows_full_access_now()
        && crate::hub::vm_boundary_peer_approves(
            vm_boundary && hub.takes_vm_boundary().await,
            cfg!(target_os = "macos"),
            control == crate::hub::Control::Peer,
            hub.approve_all_allowed(),
        );
    if m == method::SESSION_NEW && !(owner && control == crate::hub::Control::Peer) {
        let meta = params.pointer("/_meta/acpmux");
        let pick = |key: &str| {
            meta.and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .map(str::to_owned)
                .or_else(|| params.get(key).and_then(Value::as_str).map(str::to_owned))
        };
        let cwd = params.get("cwd").and_then(Value::as_str).map(Path::new).map(Path::to_path_buf);
        // The one remote start rule (`web_modes::remote_start`): the Codex bridge starts, a
        // refused family never does, and another starts only in a reviewed asking mode.
        let start =
            hub.preflight_remote_new(pick("harness"), pick("preset"), pick("model"), cwd).await?;
        if start.is_err() {
            return Err(no_reviewed_asking_mode());
        }
    }
    // A fork onto another harness (`hub/fork.rs` `Retarget`) starts that harness as a new
    // chat would: the same remote start rule, so a family with no reviewed asking mode is refused.
    // Of a chat this machine runs; a peer's chat is the peer's to judge (forwarded `via: web`).
    let peer_chat = super::session_key(params)
        .is_ok_and(|key| hub.resolve(key).is_err() && hub.resolve_remote(key).is_some());
    if m == method::SESSION_FORK
        && web
        && !peer_chat
        && let Some(harness) = params.pointer("/_meta/acpmux/harness").and_then(Value::as_str)
    {
        let model = params.pointer("/_meta/acpmux/model").and_then(Value::as_str);
        let start = hub
            .preflight_remote_new(Some(harness.to_owned()), None, model.map(str::to_owned), None)
            .await?;
        if start.is_err() {
            return Err(no_reviewed_asking_mode());
        }
        // D13 (`hub/web_control.rs` `local_claude_refusal`) on the chat the fork would be: a fork of a
        // chat the Mac started keeps its origin (`hub/fork.rs` `retarget_to`), so onto Claude it would
        // run with the Mac's Claude permissions, which a remote device never starts. A remote chain's
        // fork runs in the sandbox like its parent; an unknown chat is the peer's to judge.
        if let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key)) {
            let mut would_be = s.meta();
            // The profile and family the fork would carry (`hub/fork.rs` `Target`), a family name
            // resolved to its profile as the fork resolves it: a Claude adapter that is not Claude
            // Code itself (family `claude`) is Claude here too. No such profile: the name, and
            // `local_claude_refusal` refuses a profile it cannot read.
            let (agent, family) = super::trust_gate::resolve_harness(hub, harness).await;
            would_be.harness = agent;
            would_be.family = Some(family);
            if let Some(e) = hub.local_claude_refusal(&would_be, device) {
                return Err(e);
            }
        }
    }
    if m == method::SESSION_NEW
        && !vm_host_peer
        && !owner
        && params.get("policy").is_none_or(Value::is_null)
        && params.pointer("/_meta/acpmux/policy").is_none_or(Value::is_null)
    {
        // Fail closed: params that are not an object cannot carry the forced policy.
        if !params.set("policy", Value::String("ask".into())) {
            return Err(RpcError::invalid_params("session/new params must be an object"));
        }
    }
    let copies = matches!(
        m,
        method::SESSION_FORK
            | method::SESSION_LOAD
            | method::SESSION_RESUME
            | method::MUX_HANDOFF_PREPARE
    );
    let sets_mode = matches!(m, method::SESSION_SET_MODE | method::SESSION_SET_CONFIG_OPTION);
    if copies
        && crate::web_modes::MODE_FIELDS.iter().any(|f| {
            params.get(*f).is_some() || params.pointer(&format!("/_meta/acpmux/{f}")).is_some()
        })
    {
        return Err(RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: it carries a mode field"
        )));
    }
    // Web CONTROL of a session (not reads) needs its current mode in the
    // asking table and no drift since (`hub/web_control.rs`); the hub checks
    // again at dispatch. A permission answer that only narrows, or carries
    // the person's proof, is held to less (`Hub::web_answer_check`).
    let controls = matches!(
        m,
        method::SESSION_PROMPT
            | method::SESSION_CANCEL
            | method::MUX_QUEUE_EDIT
            // Approving runs a prompt, as a Web prompt would (`hub/queue_approve.rs`).
            | method::MUX_QUEUE_APPROVE
            | method::MUX_QUEUE_DECLINE
            | method::MUX_QUEUE_GET
            | method::MUX_PERMISSION_RESPOND
            | method::MUX_PERMISSION_GROUP_RESPOND
    );
    if m == method::MUX_HANDOFF_START && control == crate::hub::Control::Web {
        // The handoff prompts its target: the same rule as a prompt there.
        // An unknown handoff is the handler's not-found.
        let Some((target, draft)) =
            params.get("handoffId").and_then(Value::as_str).and_then(|id| hub.handoff_target(id))
        else {
            return Ok(());
        };
        let t = hub.resolve(&target).map_err(|e| {
            RpcError::invalid_params(format!(
                "{m} from a remote WebSocket connection is refused: the handoff's target cannot be resolved ({})",
                e.message
            ))
        })?;
        // A NEW target (a draft, never prompted, never drifted) in its
        // harness's own mode is moved to the asking default, like a new Web
        // session; a family with none is ended and refused.
        if let Err(e) = hub.web_control_check(&t, control, device) {
            let not_asking = e.data.as_ref().and_then(|d| d.get("reason"))
                == Some(&Value::from("remote.mode_not_asking"));
            if !(draft && not_asking) {
                return Err(e);
            }
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        } else if draft && !cloud_mobile && hub.any_mode_for_web(&t.meta()) {
            // A new Codex bridge target starts asking too (a Web connection
            // may switch it later, as any bridge session).
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        }
        return hub.web_control_check(&t, control, device);
    }
    // D13: a remote device does not change or end a Claude session the Mac
    // started either (its rules, policy, model, its life or its log).
    let mutates = matches!(
        m,
        method::MUX_SET_RULES
            | method::MUX_SET_POLICY
            | method::MUX_KILL
            | method::MUX_PAUSE
            | method::SESSION_DELETE
            | method::SESSION_CLOSE
            | method::SESSION_SET_MODEL
    );
    if web
        && mutates
        && let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key))
        && let Some(e) = hub.local_claude_refusal(&s.meta(), device)
    {
        return Err(e);
    }
    if !(copies || sets_mode || controls) {
        return Ok(());
    }
    if controls {
        let key = super::session_key(params)?;
        return match hub.resolve(key) {
            Ok(s) if m == method::MUX_PERMISSION_RESPOND => {
                let (narrows, proved) = hub.answer_shape(params);
                hub.web_answer_check(&s, control, narrows, proved, device)
            }
            Ok(s) if m == method::MUX_PERMISSION_GROUP_RESPOND => {
                let narrows = params["decision"].as_str() == Some("deny");
                hub.web_answer_check(&s, control, narrows, false, device)
            }
            Ok(s) => hub.web_control_check(&s, control, device),
            // A configured peer's session: forwarded with `via: web`, so
            // that peer applies the Web's rules on its own fresh state.
            Err(_) if hub.resolve_remote(key).is_some() => Ok(()),
            // A local not-found or ambiguous key is refused, never assumed
            // to be a peer's.
            Err(e) => Err(e),
        };
    }
    // A fork of a configured peer's chat (a live fork, a model switch onto another harness:
    // `fork_through.rs`) is that peer's `session/fork`: forwarded with `via: web`
    // (`mark_forwarded`), so the peer applies the Web's rules, D13 among them, on its own state,
    // as a control above is. A local not-found or ambiguous key is still refused below.
    if m == method::SESSION_FORK && peer_chat {
        return Ok(());
    }
    // The handler's own resolution; a source it cannot resolve (unknown, or
    // an ambiguous prefix) is refused for the Web, never passed unchecked.
    let s = super::session_key(params).and_then(|key| hub.resolve(key)).map_err(|e| {
        RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: the session cannot be resolved ({})",
            e.message
        ))
    })?;
    // D13: a copy of a Claude Code session the Mac started carries its
    // local state; a remote chain starts fresh.
    if web
        && matches!(m, method::SESSION_FORK | method::MUX_HANDOFF_PREPARE)
        && let Some(e) = hub.local_claude_refusal(&s.meta(), device)
    {
        return Err(e);
    }
    // A copy or a mode switch of a session at its owner's VM boundary is its owner's alone
    // (`hub/vm_boundary.rs`): a fork keeps the boundary.
    if sets_mode || (web && copies && s.read_meta(|m| m.vm_boundary)) {
        hub.web_control_check(&s, control, device)?;
    }
    let meta = s.meta();
    if sets_mode {
        return vm_boundary::check_mode_set(hub, &meta, owner, control, m, params).await;
    }
    // The owner's phone with Full access copies a chat in the mode it has, as it drives one
    // (`Hub::owner_phone_full_access`): the floor holds the copy's turns once that ends.
    if web && hub.owner_phone_full_access(device) {
        return Ok(());
    }
    // The owner's own daemon forks it as a fork on this machine does: in the mode it has.
    if owner {
        return Ok(());
    }
    let default = hub.config.read().await.permission_policy;
    let policy = meta.permission_policy.as_deref().and_then(|p| p.parse().ok()).unwrap_or(default);
    if !asking_policy(policy) || !mode_asks(hub, &meta, cloud_mobile).await {
        return Err(RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: the session's policy or mode does not ask"
        )));
    }
    Ok(())
}
