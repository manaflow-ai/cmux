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
//! - The name is `phone-` and the phone's link device id
//!   (`MobileHostPairedDevices.acpmuxRecordName`): a random UUID the phone makes and keeps per
//!   account, which the backend binds to the account that registered it. Only a phone paired over
//!   the account's link gets a record. So the name is the same on each of the owner's Macs, while
//!   the phone stays on that account, and no other phone's: a chat read back on another of the
//!   owner's Macs (a move that kept it Local) names the same phone there, under that Mac's own
//!   pairing and Full access for it, or no phone when that Mac has not paired it.
//! - A record written before records named their sender has no [`KEY`]. Read back, at every
//!   restart until it runs, it runs as the daemon before ran it: a queued prompt, its copy put back
//!   in the queue, a continuation or a carried turn for no machine (the Mac app's), a Retry for the
//!   credential it recorded (`auto_resume/restore.rs`). So a phone's prompt queued before the
//!   update, whose phone is turned off or removed before it runs, still runs once, as it would have
//!   before; the phone's Retry runs only while that credential is still live with Full access on
//!   (or the one that replaced it since this daemon started). One whose credential this daemon
//!   does not know is refused saying it is from before the update ([`BEFORE_UPDATE`]).

use crate::hub::{Control, Hub};
use serde_json::{Value, json};

/// The key of a Local record that names who sent it: the record name of the phone served as the
/// app, or `null` for the Mac app.
pub(in crate::hub) const KEY: &str = "phoneAsApp";

/// The sender of a Local run whose phone was removed since it was kept: no device has this id or
/// this name, so it stays refused when it is written again.
const PHONE_GONE: &str = "acpmux:phone-removed";

/// The sender of a Local Retry recorded before records named theirs whose credential this daemon
/// does not know (replaced before the update, or removed): no device has this id, so it is refused
/// as that credential was, with copy that says why ([`refusal`]).
const BEFORE_UPDATE: &str = "acpmux:before-the-update";

/// Why a run the phone served as the app sent as `device` is refused once its Full access ended
/// (`Hub::phone_as_app_ended`).
pub(in crate::hub) fn refusal(device: &str) -> &'static str {
    if device == BEFORE_UPDATE {
        return "this Retry was from before the update; send it again";
    }
    "this phone's Full access ended after it sent this (turned off on the Mac, the phone removed, or it reconnected too many times since); send it again"
}

impl Hub {
    /// What a record of a run under `control` keeps of its sender `device` ([`KEY`]): for a Local
    /// one sent by the phone served as the app, that phone's record name; `null` else.
    pub(in crate::hub) fn phone_record(&self, control: Control, device: Option<&str>) -> Value {
        match device.filter(|_| control == Control::Local) {
            None => Value::Null,
            Some(d) => json!(self.pairing.phone_name(d).unwrap_or_else(|| PHONE_GONE.to_owned())),
        }
    }

    /// The sender a Local run read back from record `msg`, written at `at`, runs for
    /// (`PromptRun::full_access_device`): the phone it names now, [`PHONE_GONE`] when that phone
    /// was removed since, `None` for the Mac app. `None` for a record from before [`KEY`] and for
    /// any other control, as before.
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
            _ => None,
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

    /// The `queued` copy of the prompt logged as `e` (`Hub::queued_copy`), naming the sender `e`
    /// names as of when `e` was written: a phone removed since, even one paired again under its
    /// name, is no longer its sender.
    pub(in crate::hub) fn queued_copy_of(
        &self,
        session: &crate::hub::Session,
        e: &crate::store::EventRecord,
        turn_id: &str,
    ) -> Result<Option<Value>, crate::rpc::RpcError> {
        let Some(mut queued) = self.queued_copy(session, &e.msg, turn_id)? else { return Ok(None) };
        let control = Control::from_recorded(e.msg.get("control").and_then(Value::as_str));
        let sender = self.restored_phone(&e.msg, control, e.at);
        crate::surge_triage::set_key(
            &mut queued,
            KEY,
            self.phone_record(control, sender.as_deref()),
        );
        Ok(Some(queued))
    }

    /// The device a Local Retry recorded before [`KEY`] runs for: the credential `id` it recorded
    /// while this daemon knows it (`Pairing::phone_name`, which follows a reissue since this daemon
    /// started), else [`BEFORE_UPDATE`]: as refused, saying why.
    pub(in crate::hub) fn recorded_retry_device(&self, id: Option<&str>) -> Option<String> {
        let known = |d: &str| self.pairing.phone_name(d).map(|_| d.to_owned());
        id.map(|d| known(d).unwrap_or_else(|| BEFORE_UPDATE.to_owned()))
    }

    /// The live phone record named `name` for a run kept since `at`, else [`PHONE_GONE`]. A
    /// sender no phone was when it was written stays so, whatever a phone is named since.
    fn phone_now(&self, name: &str, at: u64) -> String {
        if name == PHONE_GONE {
            return name.to_owned();
        }
        self.pairing.phone_named(name, at).unwrap_or_else(|| PHONE_GONE.to_owned())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "phone_sender_tests.rs"]
mod tests;
