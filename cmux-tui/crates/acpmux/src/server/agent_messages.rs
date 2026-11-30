//! Controls over the agent messages this daemon delivered or held, on this daemon only (never
//! forwarded to a peer, `peer_forward.rs`):
//!
//! - `_acpmux/prompt_withdraw`: an agent message's sender takes it back (`hub/withdraw.rs`); the
//!   unix socket only.
//! - `_acpmux/agent_pair_resume {sessionId, peerSessionId?}`: the person resumes the pairs the
//!   runaway guard paused that `sessionId` is in (`hub/agent_pairs.rs`); `peerSessionId` only
//!   picks one of them. Only a connection that proved the person key (`hub/person.rs`) on this
//!   machine (the unix socket or the app, `remote_guard.rs` refusing Web and Peer first).
//! - The person's own prompt into a chat resumes that chat's pairs too ([`person_prompt`]),
//!   except those a taken-over chat holds.
//! - `_acpmux/agent_hold {sessionId, held}`: the person takes a managed chat over, so its
//!   manager's messages wait, or hands it back, which delivers them (`hub/agent_hold.rs`). The
//!   person on this machine only, as `agent_pair_resume`.
//!
//! And `_acpmux/retry {sessionId, subagentId?}` ([`retry`]): the chat's failed last turn, retried
//! now (`hub/auto_resume/retry_turn.rs`), or with `subagentId` that failed subagent, resumed now
//! (`hub/subagent_retry_manual.rs`). It may reach a peer's chat (`peer_forward.rs`).
//!
//! And `_acpmux/inbox_digest {sessionId, dryRun?}` ([`inbox_digest`]): the agent messages waiting
//! in the chat's queue go in as one digest (`hub/inbox_digest.rs`). The unix socket only, from
//! the person or the chat's own agent (its proven caller token); never from another session's
//! agent.

use super::{Conn, Origin, session_key, str_param};
use crate::hub::{Hub, Session};
use crate::rpc::{RpcError, method};
use serde_json::Value;
use std::sync::Arc;

/// The connection is the person, on this machine.
fn local_person(conn: &Conn) -> bool {
    conn.is_person() && !conn.origin.web_class()
}

/// `_acpmux/prompt_withdraw`, `_acpmux/agent_pair_resume`, `_acpmux/retry` or
/// `_acpmux/inbox_digest`.
pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if m == method::MUX_RETRY {
        return retry(hub, conn, params).await;
    }
    if m == method::MUX_INBOX_DIGEST {
        return inbox_digest(hub, conn, params).await;
    }
    if m == method::MUX_PROMPT_WITHDRAW {
        // The unix socket only; `remote_guard.rs` refuses every other origin first.
        if conn.origin != Origin::Local {
            return Err(crate::prompt_provenance::withdraw_origin_refused());
        }
        let s = hub.resolve(session_key(params)?)?;
        // A caller that left waits no more; its notice still settles in the hub's task, and a
        // withdraw again answers what became of it (`withdraw.rs`).
        return tokio::select! {
            result = hub.prompt_withdraw(&s, params) => result,
            () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
        };
    }
    // An agent may not resume its own pair, nor take a chat over or hand it back.
    if !local_person(conn) {
        return Err(Hub::agent_pair_resume_refused());
    }
    let s = hub.resolve(session_key(params)?)?;
    if m == method::MUX_AGENT_HOLD {
        let held = params
            .get("held")
            .and_then(Value::as_bool)
            .ok_or_else(|| RpcError::invalid_params("`held` (a boolean) is required"))?;
        // The held messages come back with the logs (`restore_queue`).
        hub.pair_peer_logs(&s).await;
        hub.wait_logs().await;
        return hub.agent_hold(&s, held);
    }
    // The pairs come back with the logs (`restore_queue`): resume what they restored.
    hub.wait_logs().await;
    Ok(hub.agent_pair_resume(&s.id, str_param(params, "peerSessionId")))
}

/// `_acpmux/inbox_digest`: the unix socket only (`remote_guard.rs` refuses every other origin
/// first), and never for another session's agent. A connection that says it runs in a session
/// proves it with that session's caller token (one this run issued) and drains only that
/// session's inbox; one that names no session is trusted as the socket trusts it for every queue
/// change (`hub/inbox_digest.rs` module docs).
async fn inbox_digest(hub: &Arc<Hub>, conn: &Arc<Conn>, params: &Value) -> Result<Value, RpcError> {
    if conn.origin != Origin::Local {
        return Err(Hub::inbox_digest_origin_refused());
    }
    let s = hub.resolve(session_key(params)?)?;
    // A token this run did not issue proves no session, the one it names included.
    if conn.unproven_caller.get().is_some() && !conn.is_person() {
        return Err(Hub::inbox_digest_caller_not_proven());
    }
    if conn.caller().is_some_and(|id| id != s.id) {
        return Err(Hub::inbox_digest_other_agent());
    }
    let dry_run = params.get("dryRun").and_then(Value::as_bool).unwrap_or(false);
    hub.inbox_digest(&s, &conn.label(), dry_run).await
}

/// `_acpmux/retry`: under the caller's rules, as a prompt it sent (its control, the trust gate
/// and a paired machine's Full access). With `subagentId`, that failed subagent is resumed.
async fn retry(hub: &Arc<Hub>, conn: &Arc<Conn>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    // A retry reads the failed turn's log, and its held prompts come back with its log.
    hub.session_log(&s).await;
    let by = crate::hub::auto_resume::retry_turn::RetryBy {
        control: super::remote_guard::control_of(conn.origin, conn.auth, params),
        trust_gate: super::trust_gate::gated(conn.origin, params),
        full_access_device: super::remote_guard::sending_device(conn, params),
        from: None,
        // As for a prompt (`counts_as_person_prompt`): no agent's connection, no trigger's.
        person: !conn.agent_side() && !conn.is_trigger(),
    };
    hub.retry(&s, str_param(params, "subagentId"), by).await
}

/// Before the person's own `session/prompt` into `s` (no provenance: not an agent's message, from
/// a connection that proved the person key on this machine): every agent pair `s` is in starts
/// over, and a paused one is resumed.
///
/// And before any person's prompt, wherever it came from (a Cloud chat's comes through a
/// connection that is never the person key's: the app's Web or a peer daemon), the Cloud activity
/// report learns its time (`hub/person_prompt_at.rs`, [`counts_as_person_prompt`]).
pub(super) async fn person_prompt(
    hub: &Arc<Hub>,
    conn: &Conn,
    s: &Arc<Session>,
    agent_message: bool,
) {
    // An old acpmux CLI or a shell that declared no terminal is no person's presence either.
    let in_session = conn.agent_side();
    // A Chief's own session (its turn or compactor, `route_switch::is_chief`): the prompt is the Chief
    // host relaying a message it took from its queue, not a person at this machine. On a Chief's Cloud
    // machine it must not open the platform's 10-minute post-chat window: the machine pauses on its
    // short idle window after the Chief acts (cmuxterm-hq RFD 0037, wake on message).
    let chief = crate::hub::is_chief(&s.meta());
    if !chief && counts_as_person_prompt(agent_message, conn.is_trigger(), in_session) {
        hub.person_prompted(crate::store::now_ms());
        // Only the person's own message brings a settled chat back (`hub/auto_settle.rs`).
        hub.unsettle_on_person_prompt(s);
    }
    if !agent_message && local_person(conn) {
        // After its log and its peers' load, which restore the pairs this resumes. With every log
        // read (the usual case) it runs here, before the prompt is kept. A log still to read (a
        // restart's load pass, a cold chat) is read off the prompt's way: that read took past the
        // prompt's 5 s answer bound on a loaded Mac, and the person's own answer came back "Not
        // sent: agent_messages::person_prompt did not finish within 4.9s" (ask-c3692de0ef). The
        // pairs start over once their logs are read; the prompt never waits on them.
        if hub.pair_peer_logs_read(s) {
            hub.agent_pair_person_prompt(s);
        } else {
            let (owner, hub, s) = (hub.clone(), hub.clone(), s.clone());
            // Owned by the hub's scope: its close ends a read still running (check-spawn-owner).
            owner.scope.spawn_named("person-prompt-pairs", async move {
                hub.pair_peer_logs(&s).await;
                hub.agent_pair_person_prompt(&s);
            });
        }
    }
}

/// Whether a `session/prompt` is a person's for the Cloud activity report: not an agent's message
/// (`agent_message`: it carries another agent's, a tool's or a trigger's provenance), not from a
/// trigger's connection (an automation's delivery), and not from a connection that says it runs
/// in an acpmux session (its caller token, proven or not: a chat's own agent).
pub(super) fn counts_as_person_prompt(
    agent_message: bool,
    trigger: bool,
    in_session: bool,
) -> bool {
    !agent_message && !trigger && !in_session
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "agent_messages_person_prompt_tests.rs"]
mod person_prompt_tests;
