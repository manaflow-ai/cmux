//! `--on cloud`'s pick among the person's Cloud VMs (moved from chat_start.rs as is).

use cmux_json::JsonGet as _;
use serde_json::Value;

use super::super::cloud_start_chat::Machine;
use super::usable_vms;

/// The words of a VM title that mark a machine made for something other than chat: a fleet lease
/// (`lease-…`), a probe, the Cloud dev loop's machine (`cloud-devloop`).
const NOT_FOR_CHAT: &[&str] = &["lease", "probe", "devloop"];

/// Whether a VM titled `title` was made for something other than chat: one of its words (split
/// at anything not a letter or digit, any case) is in [`NOT_FOR_CHAT`].
fn made_for_other_than_chat(title: &str) -> bool {
    title
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|word| NOT_FOR_CHAT.iter().any(|other| word.eq_ignore_ascii_case(other)))
}

/// `--on cloud`: cmux Cloud picks the place, so the person is never asked which VM (the help:
/// "cmux Cloud runs it; where may change"; `--on vm` may still ask). Today it is the person's
/// most recently used running chat VM: running, not made for something else
/// ([`made_for_other_than_chat`]), made by the signed-in person when the list names them
/// (`account.user`), latest `last_active_at` (else `created_at`) first, the machine id breaking a
/// tie, so the same list always picks the same VM. None of those: a new VM.
pub(super) fn cloud_vm(listed: &Value) -> Result<Machine, Value> {
    let me = listed.pointer("/account/user").and_then(Value::as_str);
    let chosen = usable_vms(listed)?
        .into_iter()
        .filter(|row| row.get_str("status") == Some("running"))
        .filter(|row| !made_for_other_than_chat(row.get_str("title").unwrap_or("")))
        .filter(|row| me.is_none_or(|me| row.get_str("created_by") == Some(me)))
        .filter_map(|row| row.get_str("machine_id").map(|id| (last_used(row), id)))
        .max_by(|(left_at, left), (right_at, right)| {
            left_at.cmp(right_at).then_with(|| right.cmp(left))
        });
    Ok(chosen.map_or(Machine::New, |(_, id)| Machine::Target(id.to_owned())))
}

/// When VM `row` was last used: its `last_active_at`, else its `created_at`. The list's times are
/// one fixed form (`2026-11-10T23:56:32Z`), so their text sorts as they do.
fn last_used(row: &Value) -> Option<&str> {
    row.get_str("last_active_at").or_else(|| row.get_str("created_at"))
}
