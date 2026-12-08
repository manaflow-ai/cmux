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
//! - A Local record written before records named their sender has no [`KEY`]. One acpmux itself
//!   wrote (a trigger's, an inbox notice, its own compactions) or kept on a Mac that never paired
//!   a phone runs as the Mac app's; any other may be the phone's, which nothing in it tells
//!   apart, and is refused once ([`SENDER_UNKNOWN`], `remote.sender_unknown`).

use crate::hub::{Control, Hub};
use serde_json::{Value, json};

/// The key of a Local record that names who sent it: the record name of the phone served as the
/// app, or `null` for the Mac app.
pub(in crate::hub) const KEY: &str = "phoneAsApp";

/// The sender of a Local run read back from a record written before records named one: no
/// device has this id, so its dispatch is refused (`Hub::phone_as_app_ended`).
pub(in crate::hub) const SENDER_UNKNOWN: &str = "acpmux:sender-unknown";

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
                let own = crate::prompt_provenance::is_trigger(p.as_ref())
                    || crate::hub::inbox::is_notice(p.as_ref())
                    || crate::hub::idle::cache_compact::is_own(p.as_ref())
                    || crate::hub::cold_wake::is_own(p.as_ref())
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

    /// The live phone record named `name` for a run kept since `at`, else [`PHONE_GONE`]. A
    /// sender no phone was when it was written stays so, whatever a phone is named since.
    fn phone_now(&self, name: &str, at: u64) -> String {
        if name == PHONE_GONE || name == SENDER_UNKNOWN {
            return name.to_owned();
        }
        self.pairing.phone_named(name, at).unwrap_or_else(|| PHONE_GONE.to_owned())
    }
}

/// A sender no live phone is now: [`SENDER_UNKNOWN`] stays itself, any other is [`PHONE_GONE`].
fn gone(device: &str) -> String {
    if device == SENDER_UNKNOWN { SENDER_UNKNOWN } else { PHONE_GONE }.to_owned()
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "phone_sender_tests.rs"]
mod tests;
