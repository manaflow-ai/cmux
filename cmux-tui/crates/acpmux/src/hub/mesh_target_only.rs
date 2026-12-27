//! Which senders of a hub control or read are target only: this person's other machines control
//! them, and they control none of this person's machines (`hub_carrier_target_only.rs` has the
//! same rule for circuits). The platform refuses such a sender too; this machine does not rely on
//! that, as one hacked Cloud machine would otherwise start, stop and read chats here.
//!
//! Three sources, each enough: the hub's mark on the message (`Sender::cloud_machine`), the
//! carrier's list (`CarrierAnswer::target_peers`), and the address book (`BookDaemon::cloud`).
//! The last two are kept by key for as long as this process runs: an answer or a book that is
//! older, empty or missing takes no machine off. With none of the three (an older platform and a
//! machine it does not know as a Cloud machine, or a restart before the first answer and book)
//! `controlFrom` alone decides, as before.

use serde_json::{Value, json};

use super::Hub;
use crate::config::PermissionPolicy;
use crate::mesh::{AddressBook, Sender};
use crate::store::{SessionMeta, Tag};

impl Hub {
    /// Whether `from`, as the hub stamped it, is target only.
    /// The hub's mark is kept by key with the rest: a move it sends, the
    /// one control it may, brings a chat after this message is gone ([`settle_move`]).
    pub(crate) fn mesh_target_only_sender(&self, from: &Sender) -> bool {
        let key = from.daemon_id.as_deref().filter(|key| !key.is_empty());
        if let Some(key) = key.filter(|_| from.cloud_machine) {
            let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
            if !book.cloud_daemons.contains(key) {
                book.cloud_daemons.insert(key.to_owned());
            }
        }
        from.cloud_machine || key.is_some_and(|key| self.mesh_target_only(key))
    }

    /// Whether the machine whose hub `daemonId` is `key` is target only.
    pub(crate) fn mesh_target_only(&self, key: &str) -> bool {
        #[cfg(feature = "hub-carrier")]
        if self.hub_carrier.get().is_some_and(|carrier| carrier.names_target_only(key)) {
            return true;
        }
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).cloud_daemons.contains(key)
    }

    /// Keep the Cloud machines `book` names, by `daemonId`: a host name is not proof, and the
    /// person's own Mac may have the same one.
    pub(super) fn keep_cloud_daemons(&self, book: &AddressBook) {
        let cloud = book.daemons.iter().filter(|d| d.cloud).map(|d| d.daemon_id.clone());
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).cloud_daemons.extend(cloud);
    }
}

/// A chat that a target-only machine moved here (`transfer_guard.rs` `guard_session`): its file is
/// that machine's word, so it names no approval this machine gave. The chat asks (one that denies
/// everything still does), in no mode, rule or option that approves by itself, and what waits in
/// it runs once the person here continues the chat (`session_hold.rs` `HELD_MOVED`).
pub(super) fn settle_move(meta: &mut SessionMeta) {
    let denies = meta.permission_policy.as_deref().and_then(|p| p.parse().ok())
        == Some(PermissionPolicy::DenyAll);
    if !denies {
        meta.permission_policy = Some(PermissionPolicy::Ask.to_string());
    }
    meta.policy_source = Some(super::policy_source::SET.to_owned());
    meta.permission_rules = None;
    meta.mode_set_by_cmux = None;
    meta.mode_held = None;
    meta.preset_mode_approval = None;
    let family = crate::web_modes::mode_family(meta);
    if crate::web_modes::mode_of(meta).is_some_and(|m| !super::start_mode::asks(&m, &family)) {
        let mut modes = meta.modes.as_deref().cloned().unwrap_or(Value::Null);
        if let Some(modes) = modes.as_object_mut() {
            modes.remove("currentModeId");
        }
        meta.modes = Some(modes.into());
    }
    // Its model, effort and speed stay; any other option may be one that approves.
    let kept = |o: &&Value| {
        let id = o.get("id").and_then(Value::as_str).unwrap_or_default();
        crate::web_modes::FREE_CONFIG_IDS.contains(&id)
            || crate::web_modes::CARRIED_CONFIG_IDS.contains(&id)
    };
    if let Some(options) = meta.config_options.as_deref().and_then(Value::as_array) {
        let options: Vec<Value> = options.iter().filter(kept).cloned().collect();
        meta.config_options = Some(json!(options).into());
    }
    hold_move(meta);
}

/// What waits in a chat another machine wrote runs once the person here continues the chat
/// (`session_hold.rs` `HELD_MOVED`).
pub(super) fn hold_move(meta: &mut SessionMeta) {
    let held = Tag { value: super::session_hold::HELD_MOVED.to_owned(), expires_at: None };
    meta.tags.insert(super::session_hold::TAG.to_owned(), held);
}

/// Whether the `session.json` `meta` is of a chat [`hold_move`] held.
pub(super) fn moved_held(meta: &Value) -> bool {
    meta.pointer("/tags/acpmux.sessionHold/value").and_then(Value::as_str)
        == Some(super::session_hold::HELD_MOVED)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_target_only_tests.rs"]
mod tests;
