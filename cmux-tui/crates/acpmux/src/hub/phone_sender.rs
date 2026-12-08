//! Part of `Hub` (declared in `remote_floor.rs`). Who sent a Local run acpmux keeps to run later,
//! as its records keep it: the phone served as the app (`server/pairing.rs` `origin_of`) or the
//! Mac app. Such a run is the app's only while that phone's Full access holds
//! (`Hub::phone_as_app_ended`), so a restart, an edit or a move never makes the phone's words
//! the Mac app's.
//!
//! - A record names the phone by its pairing record name ([`KEY`]), never its credential's id:
//!   the Mac app issues the phone a new credential at each launch and reconnect under one name
//!   (`Pairing::issue_phone`), and the map of replaced ids is this process's only
//!   (`Pairing::current_phone`). A Local record names `null` for the Mac app's own run.
//! - Read back, the name is the live phone record of that name, unless the person removed a phone
//!   of that name since the record was written (`Pairing::phone_named`): then no device, and the
//!   run is refused (`remote.full_access_ended`).
//! - A Local record written before records named their sender has no [`KEY`]. It is the Mac's
//!   when acpmux itself wrote it (a trigger's, an inbox notice, its own compactions), when its
//!   provenance says it came by another way than the app's connection (`transport`, which acpmux
//!   stamps: the phone served as the app comes only as `app`), or on a Mac that never paired a
//!   phone. Any other may be the phone's or the person's, which nothing in it tells apart
//!   ([`SENDER_UNKNOWN`]): queued, it waits for the person's own Resume or Send now, which take
//!   it over as theirs ([`Hub::take_over_unknown`]). It never goes in by itself: a rate limit's
//!   reset, a continuation, a Retry, an agent's Resume or Send now leave it held
//!   ([`QueuedPrompt::let_go`], `queue_approve.rs` `may_send_now`), and a dispatch that still
//!   reaches it refuses it (`remote.sender_unknown`).

use crate::hub::queue::{PromptRun, QueuedPrompt};
use crate::hub::{Control, Hub};
use serde_json::{Value, json};

/// The key of a Local record that names who sent it: the record name of the phone served as the
/// app, or `null` for the Mac app.
pub(in crate::hub) const KEY: &str = "phoneAsApp";

/// Who takes over a prompt whose sender is unknown ([`Hub::take_over_unknown`]): their control,
/// whether the trust gate holds them, and their paired device.
pub(in crate::hub) type By<'a> = (Control, bool, Option<&'a str>);

/// The sender of a Local run read back from a record written before records named one: no
/// device has this id, so its dispatch is refused (`Hub::phone_as_app_ended`).
pub(in crate::hub) const SENDER_UNKNOWN: &str = "acpmux:sender-unknown";

/// The `reason` of the `queue_paused` that holds, at the restart into this update, what waits for
/// the person as its sender is unknown (`queue_restore.rs`): clients say so, not "after an error".
pub(in crate::hub) const PAUSED: &str = "sender_unknown";

/// The sender of a Local run whose phone was removed since it was kept: no device has this id or
/// this name, so it stays refused when it is written again.
const PHONE_GONE: &str = "acpmux:phone-removed";

impl Hub {
    /// What a record of a run under `control` keeps of its sender `device` ([`KEY`]): for a Local
    /// one sent by the phone served as the app, that phone's record name; `null` else.
    pub(in crate::hub) fn phone_record(&self, control: Control, device: Option<&str>) -> Value {
        match device.filter(|_| control == Control::Local) {
            None => Value::Null,
            Some(d) => json!(self.pairing.phone_name(d).unwrap_or_else(|| gone(d))),
        }
    }

    /// The sender a Local run read back from record `msg`, written at `at`, runs for
    /// (`PromptRun::full_access_device`): the phone it names now, [`PHONE_GONE`] when that phone
    /// was removed since, [`SENDER_UNKNOWN`] for a record from before [`KEY`] that may be the
    /// phone's, `None` for the Mac app. `None` for any other control, as before.
    pub(in crate::hub) fn restored_phone(
        &self,
        msg: &Value,
        control: Control,
        at: u64,
    ) -> Option<String> {
        if control != Control::Local {
            return None;
        }
        match msg.get(KEY) {
            Some(Value::String(name)) => Some(self.phone_now(name, at)),
            Some(_) => None,
            None => {
                let p = crate::prompt_provenance::recorded(msg);
                // How it came, as acpmux stamped it: an agent's message over the unix socket, a
                // trigger's. A provenance from before stamps is older than the phone as the app.
                let transport = |p: &Value| p.get(crate::prompt_provenance::TRANSPORT).cloned();
                let own = crate::prompt_provenance::is_trigger(p.as_ref())
                    || crate::hub::inbox::is_notice(p.as_ref())
                    || crate::hub::idle::cache_compact::is_own(p.as_ref())
                    || crate::hub::cold_wake::is_own(p.as_ref())
                    || p.as_ref().is_some_and(|p| transport(p) != Some(json!("app")))
                    || !self.pairing.ever_paired_phone();
                (!own).then(|| SENDER_UNKNOWN.to_owned())
            }
        }
    }

    /// The device of a turn a restart adopts or runs on (`hosts.rs`, `carried_turn.rs`), from its
    /// `turn_started` or `carriedTo` record's `device` written at `at`: a Web turn's paired
    /// device as logged, a Local one's phone by its record name ([`Self::recorded_device`]).
    /// A Local turn logged before it named one is the Mac app's, as it was: it runs already.
    pub(in crate::hub) fn logged_device(
        &self,
        control: Control,
        device: Option<&str>,
        at: u64,
    ) -> Option<String> {
        match control {
            Control::Web => device.map(str::to_owned),
            Control::Local => device.map(|name| self.phone_now(name, at)),
            _ => None,
        }
    }

    /// [`Self::logged_device`] of a Local turn only: a carried one's Web turn names none, as before.
    pub(in crate::hub) fn logged_phone(
        &self,
        control: Control,
        device: Option<&str>,
        at: u64,
    ) -> Option<String> {
        self.logged_device(control, device, at).filter(|_| control == Control::Local)
    }

    /// The `device` a `turn_started` or `carriedTo` record keeps ([`Self::logged_device`]).
    pub(in crate::hub) fn recorded_device(&self, control: Control, device: Option<&str>) -> Value {
        match control {
            Control::Web => json!(device),
            _ => self.phone_record(control, device),
        }
    }

    /// `write` (a prompt's write to its agent, `turns.rs`) unless the Full access of the phone
    /// served as the app that sent it under `control` ended since its last check.
    pub(in crate::hub) async fn unless_phone_ended<T>(
        &self,
        control: Control,
        device: Option<&str>,
        write: impl std::future::Future<Output = Result<T, crate::rpc::RpcError>>,
    ) -> Result<T, crate::rpc::RpcError> {
        match self.phone_as_app_ended(control, device) {
            Some(e) => Err(e),
            None => write.await,
        }
    }

    /// The person's Resume (`prompt` none: every held prompt goes) or Send now of one prompt by
    /// its `editor` (`queue_edit.rs`), in `queue`, locked by the caller: each queued prompt it lets
    /// go whose sender is unknown ([`SENDER_UNKNOWN`]) is theirs now, under the stricter of its
    /// rules and theirs, `by` (`PromptRun::restricted`), so the phone's words run as the app only
    /// on the phone's own Send now, and the person's on theirs. Send now takes one only its sender
    /// may change (`author::may_change`). Anyone else's Resume or Send now leaves them held
    /// ([`QueuedPrompt::let_go`]). Not kept across a restart: one that had not run waits again.
    pub(in crate::hub) fn take_over_unknown(
        queue: &mut [QueuedPrompt],
        prompt: Option<(&str, crate::author::Editor<'_>)>,
        (control, trust_gate, device): By<'_>,
    ) {
        let named = |q: &QueuedPrompt| match prompt {
            None => true,
            Some((id, editor)) => {
                id == q.prompt_id && crate::author::may_change(editor, q.sender()).is_ok()
            }
        };
        for q in queue.iter_mut().filter(|q| q.sender_unknown() && named(q)) {
            let run = PromptRun { full_access_device: None, ..(*q.run).clone() };
            q.run = std::sync::Arc::new(run.restricted(control, trust_gate, device));
        }
    }

    /// Logs `queue_resumed` (`msg`) for what a release let go, under the lock of `queue`, then
    /// `queue_paused` with reason [`PAUSED`] for what it left held as its sender is unknown
    /// ([`QueuedPrompt::let_go`]): a client still shows those wait for the person, not that the
    /// queue runs (`resume_queue`, `resume_held`, `digest.rs`).
    pub(in crate::hub) fn log_resumed(
        &self,
        session: &crate::hub::Session,
        queue: &[QueuedPrompt],
        msg: Value,
    ) {
        self.append(session, "mux", "queue_resumed", msg);
        let held = queue.iter().filter(|q| q.held && q.sender_unknown());
        let held: Vec<&str> = held.map(|q| q.prompt_id.as_str()).collect();
        if !held.is_empty() {
            self.append(session, "mux", "queue_paused", json!({"held": held, "reason": PAUSED}));
        }
    }

    /// The `queued` copy of the prompt logged as `e` (`Hub::queued_copy`), naming the sender `e`
    /// names as of when `e` was written: a phone removed since, even one paired again under its
    /// name, is no longer its sender.
    pub(in crate::hub) fn queued_copy_of(
        &self,
        session: &crate::hub::Session,
        e: &crate::store::EventRecord,
        turn_id: &str,
    ) -> Option<Value> {
        let mut queued = self.queued_copy(session, &e.msg, turn_id)?;
        let control = Control::from_recorded(e.msg.get("control").and_then(Value::as_str));
        let sender = self.restored_phone(&e.msg, control, e.at);
        queued[KEY] = self.phone_record(control, sender.as_deref());
        Some(queued)
    }

    /// The live phone record named `name` for a run kept since `at`, else [`PHONE_GONE`]. A
    /// sender no phone was when it was written stays so, whatever a phone is named since.
    fn phone_now(&self, name: &str, at: u64) -> String {
        if name == PHONE_GONE || name == SENDER_UNKNOWN {
            return name.to_owned();
        }
        self.pairing.phone_named(name, at).unwrap_or_else(|| PHONE_GONE.to_owned())
    }
}

impl QueuedPrompt {
    /// Whether its sender is unknown ([`SENDER_UNKNOWN`]): it waits for the person's Resume or
    /// Send now, never goes in by itself (`QueuedPrompt::goes_in_by_itself`).
    pub(in crate::hub) fn sender_unknown(&self) -> bool {
        self.run.full_access_device.as_deref() == Some(SENDER_UNKNOWN)
    }

    /// Lets it go when held (`Hub::resume_queue`, `Hub::resume_held`: a Resume, a rate limit's
    /// reset, a continuation that ended well, a Retry), unless its sender is unknown: that waits
    /// for the person's own Resume or Send now ([`Hub::take_over_unknown`]). Whether it was held.
    pub(in crate::hub) fn let_go(&mut self) -> bool {
        !self.sender_unknown() && std::mem::take(&mut self.held)
    }
}

/// A sender no live phone is now: [`SENDER_UNKNOWN`] stays itself, any other is [`PHONE_GONE`].
fn gone(device: &str) -> String {
    if device == SENDER_UNKNOWN { SENDER_UNKNOWN } else { PHONE_GONE }.to_owned()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "phone_sender_tests.rs"]
mod tests;
