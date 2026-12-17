//! The daemon's acpmux calls for agent messages (bead cx-55d27, PR 4): the
//! pump's hand-over of one queued message (`mux/agent_message_pump.rs`) and
//! the withdraw `agent.message.unsend` asks for. Each opens its own link to
//! this machine's acpmux socket, as the local unix-socket client acpmux
//! requires for `_acpmux/prompt_withdraw`, and never starts acpmux.

use crate::panic_free::JsonFields;
use std::sync::mpsc::sync_channel;
use std::time::Duration;

use serde_json::{Value, json};

use super::super::Refusal;
use super::{AcpmuxLink, AcpmuxSocket, Inbound, LinkError, lane_refusal};
use crate::agent_message_prompt::{provenance, render};
use crate::mux::agent_message_pump::{Handover, PhoneWait};
use crate::state::agent_message_unsend::{WithdrawError, Withdrawn, clip};

/// How long a hand-over waits for acpmux to name the session.
const INFO_TIMEOUT: Duration = Duration::from_secs(2);
/// How long it waits for acpmux to accept the prompt (queued or started).
const ACCEPT_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a withdraw waits; acpmux waits up to 5 s for its notice.
const WITHDRAW_TIMEOUT: Duration = Duration::from_secs(10);
const PROMPT_THREAD_STACK_BYTES: usize = 256 * 1024;
/// The spec's limit on an unsend's `error.acpmux_reason`, in UTF-8 bytes.
const ACPMUX_REASON_MAX: usize = 128;

/// `_acpmux/info` for `session` without waiting for acpmux to read its chat logs
/// after a restart: these calls need only the session's id, which the session
/// list holds, and a large log store takes longer than [`INFO_TIMEOUT`].
pub(super) fn info_params(session: &str) -> Value {
    json!({"sessionId": session, "waitLogs": false})
}

/// Where a prompt presents the host sender token (acpmux `sender_token::META_KEY`), and the
/// feature an acpmux lists at `initialize` when it takes the token out of every request before
/// anything keeps it (acpmux `sender_token::FEATURE`): an acpmux without it is never sent one.
const SENDER_TOKEN_KEY: &str = "senderToken";
const SENDER_TOKEN_FEATURE: &str = "senderToken";

fn drop_sender_token(meta: &mut Value) {
    if let Some(fields) = meta.as_object_mut() {
        fields.remove(SENDER_TOKEN_KEY);
    }
}

/// What the hand-over hears first.
enum Heard {
    Accepted,
    Answered(Result<Value, LinkError>),
}

impl crate::mux::Mux {
    /// Hands `message` to the acpmux session `recipient` (`acp:<id>`) as a
    /// prompt whose id is the message id, with its provenance, steered into a
    /// running turn when its agent steers; delivered once
    /// acpmux accepts it (`_acpmux/prompt_accepted`) or answers its turn.
    pub(crate) fn acp_prompt_message(&self, message: &Value, recipient: &str) -> Handover {
        let (Some(session), Some(id)) =
            (recipient.strip_prefix("acp:"), message.field("id").as_str())
        else {
            return Handover::Unreachable;
        };
        // Steered into a running turn when the agent steers, so a busy recipient reads it at its
        // next tool boundary instead of after its turn; acpmux queues it for an agent that does
        // not. A steer without `interrupt` never stops the turn; only an explicit interrupt
        // (`_meta.acpmux.interrupt`, or the queue's `interrupt` op, `queue_edit.rs`) does.
        let mut meta = json!({"steer": true, "promptId": id, "resend": true});
        if let Some(provenance) = provenance(message, recipient) {
            // The host token its local sender presented (`agent_message_sender_token.rs`), which
            // acpmux takes out first and checks: a match labels the named sender verified.
            if provenance.get("fromName").is_some()
                && let Some(token) = crate::agent_message_sender_token::presented(id)
            {
                meta.insert(SENDER_TOKEN_KEY, json!(token));
            }
            meta.insert("provenance", provenance);
        }
        let text = render(std::slice::from_ref(message));
        // A message a paired phone's daemon lane sent goes as that phone (T45): acpmux applies
        // its own Full access, as to the phone's own prompt.
        let phone = message[crate::mux::agent_message_pump::PHONE_LANE_FIELD].as_str();
        if phone.is_some() {
            drop_sender_token(&mut meta);
        }
        let handover = self.acp_prompt_with_scope(phone, session, id, text, meta, false);
        if matches!(handover, Handover::Delivered | Handover::Failed(_)) {
            crate::agent_message_sender_token::forget(id);
        }
        handover
    }

    /// Hands `text` to the acpmux session `session` as one prompt whose id
    /// is `prompt_id`, with `meta` as its `_meta.acpmux`; delivered once
    /// acpmux accepts it (`_acpmux/prompt_accepted`) or answers its turn.
    pub(crate) fn acp_prompt(
        &self,
        session: &str,
        prompt_id: &str,
        text: String,
        meta: Value,
    ) -> Handover {
        self.acp_prompt_with_scope(None, session, prompt_id, text, meta, false)
    }

    /// Hands a diff-comments review only to a session owned by this daemon.
    /// The diff page routes the operation to the session host; agent.message
    /// sends use [`acp_prompt`] and keep their peer-forwarding behavior. A
    /// review a paired phone's daemon lane sends (`phone`) goes as that phone.
    pub(crate) fn acp_prompt_diff_comments(
        &self,
        phone: Option<&str>,
        session: &str,
        prompt_id: &str,
        text: String,
        meta: Value,
    ) -> Handover {
        self.acp_prompt_with_scope(phone, session, prompt_id, text, meta, true)
    }

    /// The hand-over, on a link that names `phone` when a paired phone's daemon lane sent it
    /// (acpmux serves that link by the phone's own Full access: on, as this socket; off, under
    /// the Web rules; removed, refused), else on the daemon's own.
    fn acp_prompt_with_scope(
        &self,
        phone: Option<&str>,
        session: &str,
        prompt_id: &str,
        text: String,
        meta: Value,
        require_local: bool,
    ) -> Handover {
        let Some(socket) = self.control_clients().agent_sessions.socket() else {
            return Handover::Unreachable;
        };
        let socket = AcpmuxSocket::for_phone(socket, phone.map(str::to_owned));
        let (heard, hearing) = sync_channel::<Heard>(4);
        let accepted = heard.clone();
        let prompt_id = prompt_id.to_owned();
        let link = match AcpmuxLink::open(&socket, move |inbound| {
            if let Inbound::Notification(method, params) = inbound
                && method == "_acpmux/prompt_accepted"
                && params.get("promptId").and_then(Value::as_str) == Some(prompt_id.as_str())
            {
                let _ = accepted.try_send(Heard::Accepted);
            }
        }) {
            Ok(link) => link,
            // The phone was removed (or this acpmux serves no phone lane): it never runs. A phone
            // whose pairing record has not come yet takes it once it has (`device.pending`).
            Err(error) => {
                return match lane_refusal(&error) {
                    Some(Refusal::PhoneRemoved) => Handover::PhoneRemoved,
                    Some(Refusal::PhoneLanePending) => Handover::PhoneWaits(PhoneWait::Pending),
                    None => Handover::Unreachable,
                    Some(_) => Handover::Failed(error.to_string()),
                };
            }
        };
        // Only a session acpmux runs, by its exact id, takes the prompt. The lookup is a read on
        // the daemon's own link: a phone's lane held to the Web's rules may read less.
        let known = match socket.phone() {
            None => link.call("_acpmux/info", info_params(session), INFO_TIMEOUT),
            Some(_) => match AcpmuxLink::connect(socket.path(), |_| {}) {
                Ok(own) => {
                    let known = own.call("_acpmux/info", info_params(session), INFO_TIMEOUT);
                    own.close();
                    known
                }
                Err(_) => Err(LinkError::Closed),
            },
        };
        if !known.is_ok_and(|info| session_info(&info, session, require_local)) {
            link.close();
            return Handover::Unreachable;
        }
        let mut meta = meta;
        if meta.get(SENDER_TOKEN_KEY).is_some()
            && !link.features(INFO_TIMEOUT).iter().any(|f| f == SENDER_TOKEN_FEATURE)
        {
            drop_sender_token(&mut meta);
        }
        let params = json!({
            "sessionId": session,
            "prompt": [{"type": "text", "text": text}],
            "_meta": {"acpmux": meta},
        });
        // The turn's own answer comes when it ends; the link closes first.
        let caller = link.clone();
        let spawned = std::thread::Builder::new()
            .name("mux-agent-message-prompt".into())
            .stack_size(PROMPT_THREAD_STACK_BYTES)
            .spawn(move || {
                let answer = caller.call("session/prompt", params, ACCEPT_TIMEOUT);
                let _ = heard.try_send(Heard::Answered(answer));
            });
        if spawned.is_err() {
            link.close();
            return Handover::Unreachable;
        }
        let handover = match hearing.recv_timeout(ACCEPT_TIMEOUT) {
            Ok(Heard::Accepted | Heard::Answered(Ok(_))) => Handover::Delivered,
            // A session moving to another machine takes prompts again later.
            Ok(Heard::Answered(Err(LinkError::Rpc(message, data))))
                if message.starts_with("transfer.")
                    || data
                        .get("reason")
                        .and_then(Value::as_str)
                        .is_some_and(|reason| reason.starts_with("transfer.")) =>
            {
                Handover::Unreachable
            }
            // The phone was removed after its lane opened (acpmux `pairing::device_refusal`).
            Ok(Heard::Answered(Err(LinkError::Rpc(_, data))))
                if socket.phone().is_some() && data.field("reason") == "device.revoked" =>
            {
                Handover::PhoneRemoved
            }
            // The phone's Full access changed after its lane opened, on or off: acpmux ran
            // nothing, and the next hand-over goes on a fresh lane under the rules it has now.
            Ok(Heard::Answered(Err(LinkError::Rpc(_, data))))
                if socket.phone().is_some()
                    && data.field("reason") == "device.full_access_changed" =>
            {
                Handover::PhoneWaits(PhoneWait::AccessChanged)
            }
            Ok(Heard::Answered(Err(
                LinkError::Rpc(message, _)
                | LinkError::MethodNotFound(message)
                | LinkError::BadList(message),
            ))) => Handover::Failed(message),
            // The prompt went out and no answer came: acpmux may run it, and
            // a resend under the same id runs it once.
            Ok(Heard::Answered(Err(LinkError::Closed))) => {
                Handover::Unsettled("acpmux closed the link before accepting the prompt".into())
            }
            Ok(Heard::Answered(Err(LinkError::Timeout))) | Err(_) => {
                Handover::Unsettled("acpmux did not accept the prompt in time".into())
            }
        };
        link.close();
        handover
    }

    /// `_acpmux/prompt_withdraw {sessionId, msgId}` on `session`: acpmux's
    /// outcome, or why there is none. On the daemon's own link whoever asks (acpmux takes it from
    /// its unix socket only): it takes back a prompt not yet run and runs nothing, so a phone's
    /// Full access (T45) gives or keeps nothing here.
    pub(crate) fn acp_withdraw_message(
        &self,
        session: &str,
        message_id: &str,
    ) -> Result<Withdrawn, WithdrawError> {
        let socket =
            self.control_clients().agent_sessions.socket().ok_or(WithdrawError::Unavailable)?;
        let link = AcpmuxLink::connect(&socket, |_| {}).map_err(|_| WithdrawError::Unavailable)?;
        let answer = link.call(
            "_acpmux/prompt_withdraw",
            json!({"sessionId": session, "msgId": message_id}),
            WITHDRAW_TIMEOUT,
        );
        let withdrawn = Self::withdraw_answer(answer);
        // acpmux answers a withdraw on its own daemon only, but forwards a
        // peer's session's `_acpmux/info` and prompts: a session it still
        // names may run the prompt, so only one it cannot name is gone.
        let withdrawn = match withdrawn {
            Ok(Withdrawn::NoSession) => {
                let info = link.call("_acpmux/info", info_params(session), INFO_TIMEOUT);
                match info {
                    Ok(info) if session_info(&info, session, false) => Ok(Withdrawn::NotFound),
                    // acpmux names another session, or its own lookup
                    // (`Hub::resolve`) knows none here or on a peer.
                    Ok(_) => Ok(Withdrawn::NoSession),
                    Err(LinkError::Rpc(message, _))
                        if message.starts_with("no session matches") =>
                    {
                        Ok(Withdrawn::NoSession)
                    }
                    // A forward to a peer that failed, or no answer: the
                    // peer may hold the prompt.
                    Err(
                        LinkError::Rpc(..)
                        | LinkError::MethodNotFound(_)
                        | LinkError::Closed
                        | LinkError::Timeout
                        | LinkError::BadList(_),
                    ) => Err(WithdrawError::Unavailable),
                }
            }
            other => other,
        };
        link.close();
        withdrawn
    }

    /// acpmux's answer to `_acpmux/prompt_withdraw`.
    fn withdraw_answer(answer: Result<Value, LinkError>) -> Result<Withdrawn, WithdrawError> {
        match answer {
            Ok(reply) => match reply.get("outcome").and_then(Value::as_str) {
                Some("unsent") => Ok(Withdrawn::Unsent),
                Some("retracted") => Ok(Withdrawn::Retracted),
                Some("too_late") => Ok(Withdrawn::TooLate),
                _ => Err(WithdrawError::Refused("withdraw.unknown_outcome".to_owned())),
            },
            Err(LinkError::Rpc(message, data)) => withdraw_refusal(&message, &data),
            // An acpmux from before the method refuses it as any other error.
            Err(LinkError::MethodNotFound(message)) => withdraw_refusal(&message, &Value::Null),
            Err(LinkError::Closed | LinkError::Timeout | LinkError::BadList(_)) => {
                Err(WithdrawError::Unavailable)
            }
        }
    }
}

/// `_acpmux/info` can resolve a session mirrored from a peer. Diff-comment
/// sends run on the session host, so they require a local session; the generic
/// agent-message path allows acpmux to forward a peer session.
fn session_info(info: &Value, session: &str, require_local: bool) -> bool {
    info.get("sessionId").and_then(Value::as_str) == Some(session)
        && (!require_local || info.get("peer").is_none_or(Value::is_null))
}

/// acpmux's error answer to `_acpmux/prompt_withdraw`: its message and its
/// `data`.
fn withdraw_refusal(message: &str, data: &Value) -> Result<Withdrawn, WithdrawError> {
    // acpmux names a refusal in `data.reason`, or before the first colon of
    // its message (`transfer.moving: …`); a blank one names none.
    let reason = data
        .get("reason")
        .and_then(Value::as_str)
        .unwrap_or_else(|| message.split(':').next().unwrap_or_default())
        .trim()
        .to_owned();
    if reason == "withdraw.not_found" {
        Ok(Withdrawn::NotFound)
    } else if message.starts_with("no session matches") {
        // acpmux's session lookup (`Hub::resolve`) names no reason; its
        // message is the stable part.
        Ok(Withdrawn::NoSession)
    } else if reason.is_empty() {
        Err(WithdrawError::Refused("withdraw.refused".to_owned()))
    } else {
        // The spec's limit on `error.acpmux_reason`.
        Err(WithdrawError::Refused(clip(&reason, ACPMUX_REASON_MAX)))
    }
}

#[cfg(test)]
#[path = "agent_message_acpmux_tests.rs"]
mod tests;
