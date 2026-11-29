//! With AutoCloud on (`cloud.autoCloud`, default off), the Cloud side of Auto is the person's
//! agent VM (RFD 0144: one agent VM, separate work VMs). That is the VM their harness login lives
//! on, made there by the provider's own sign-in and run by the unmodified CLI. A new chat that
//! leaves a busy Mac goes there, so it reuses that login. Only work (run VMs, sub-agents' forks)
//! leaves the agent VM, and a work VM never holds the login (acpmux `placement/work_vm_login.rs`).
//!
//! Before this, Auto's Cloud route was always `Machine::New`. `cloud_start_chat` turns that into
//! a freshly named machine (`unused_name`), so every chat got a new VM with no login on it: the
//! VM sign-in card every time, or a token sent from the Mac. The app's Cloud send already reuses
//! the person's own machine (`link/start_chat_cli/pick.rs` `reuse`), and this rule follows it.
//!
//! The agent VM is the person's own chat VM (made by the signed-in person when the list names
//! them, not made for something else: `chat_start.rs` `made_for_other_than_chat`) that takes
//! work now or after a resume. Among those, a running one comes before a paused one (the start resumes
//! it). Then the most recently used, and the machine id breaks a tie, so the same list always
//! picks the same VM and two chats in a row share one. If the person has none, the chat gets a
//! new VM, which then becomes the agent VM. If one is still being made, the chat starts here
//! rather than making a second.

use cmux_json::JsonGet as _;
use serde_json::Value;

use super::super::super::cloud_start_chat::Machine;
use super::super::{last_used, made_for_other_than_chat, usable_vms};

/// The statuses of a VM that takes work now: running or on its way up.
const OPEN: &[&str] = &["running", "starting", "provisioning"];
/// The statuses of a VM that takes work after a resume.
const RESUMES: &[&str] = &["paused", "pausing"];

/// Where Auto's Cloud chat goes with AutoCloud on, from the app's `cloud list-machines` answer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum AgentVm {
    /// The person's agent VM, or a new one when they have none ([`Machine::New`]).
    On(Machine),
    /// Their agent VM is still being made, so there is no VM to start on yet.
    Making,
}

/// The person's agent VM in `listed` (module docs). An unreadable list (signed out, or not
/// loaded) gives `Machine::New`, as Auto did before, and the Cloud start reads and refuses it
/// itself.
pub(super) fn pick(listed: &Value) -> AgentVm {
    let Ok(usable) = usable_vms(listed) else { return AgentVm::On(Machine::New) };
    let me = listed.pointer("/account/user").and_then(Value::as_str);
    let chosen = usable
        .into_iter()
        .filter(|row| {
            let status = row.get_str("status").unwrap_or("");
            OPEN.contains(&status) || RESUMES.contains(&status)
        })
        .filter(|row| !made_for_other_than_chat(row.get_str("title").unwrap_or("")))
        .filter(|row| me.is_none_or(|me| row.get_str("created_by") == Some(me)))
        .filter_map(|row| {
            let open = OPEN.contains(&row.get_str("status").unwrap_or(""));
            row.get_str("machine_id").map(|id| (open, last_used(row), id))
        })
        .max_by(|(l_open, l_at, l_id), (r_open, r_at, r_id)| {
            l_open.cmp(r_open).then_with(|| l_at.cmp(r_at)).then_with(|| r_id.cmp(l_id))
        });
    if let Some((_, _, id)) = chosen {
        return AgentVm::On(Machine::Target(id.to_owned()));
    }
    let making = listed
        .get("creating")
        .and_then(Value::as_array)
        .is_some_and(|rows| rows.iter().any(|row| row.get_str("status") != Some("failed")));
    if making { AgentVm::Making } else { AgentVm::On(Machine::New) }
}

#[cfg(test)]
#[path = "agent_vm_tests.rs"]
mod tests;
