//! Which Cloud machine a Cloud send runs on. A retry of the same send stays on
//! the machine its first try took, preserving its tab key. A new send always
//! makes a new machine (the user, 2026-11-29: "never reuse any machines ...
//! always make new ones"): reusing the person's own made a chat wait on an old
//! paused machine's resume (about 70 s) and then on an image the carrier
//! refuses (409 cloud.carrier.image_unsupported), never connecting. The person
//! still picks a machine of theirs by name (`--on vm:NAME`, the UI's picker).

use std::collections::BTreeSet;

use super::ledger::{Ledger, Send};

/// One Cloud machine as the App lists it (`start_chat_plan_entry`): a pin to
/// one is kept while it is listed, a new send reuses the person's own
/// ([`reuse`]), and their titles keep a new machine's name unique.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct Candidate {
    pub(crate) id: String,
    #[serde(default)]
    pub(crate) title: String,
    /// The machine's disk in MB as the App's list knows it (`disk_mb`); None for a list that names none.
    #[serde(default)]
    pub(crate) disk_mb: Option<i64>,
    #[serde(default)]
    pub(crate) environment: Option<String>,
    #[serde(default)]
    pub(crate) claude_ready: bool,
    #[serde(default)]
    pub(crate) slug: Option<String>,
    /// The person who made it, when the server says.
    #[serde(default)]
    pub(crate) created_by: Option<String>,
    /// The shown status: `running`, `paused`, `starting`, `failed`, ...
    #[serde(default)]
    pub(crate) status: String,
    /// Whether this App's link to its daemon is up.
    #[serde(default)]
    pub(crate) connected: bool,
    /// This send's automatic pick took it and it could not connect (the plan's `unreachable`): never taken
    /// again by the same send, so it falls back to another machine or a new one.
    #[serde(skip)]
    pub(crate) unreachable: bool,
}

/// The name a machine made for chats gets.
pub(crate) const CHATS_NAME: &str = "cloud-chats";

/// The name a new machine for chats gets: the chat's repo or folder name (`local`, "cmux", then
/// "cmux 2"; cmux-cloud-machine `rules::folder_default_name`), else [`CHATS_NAME`], else
/// `cloud-chats-N` from 2, unique among `taken` (trimmed, in any case). Leo, 2026-12-03, on a
/// machine named by a number: "why is it called cloud machine 7 anyways".
pub(crate) fn new_machine_name<'a>(
    taken: impl IntoIterator<Item = &'a str>,
    local: Option<&str>,
) -> String {
    let taken: Vec<String> = taken.into_iter().map(str::to_owned).collect();
    if let Some(base) = local.and_then(cmux_cloud_machine::folder_name::read) {
        return cmux_cloud_machine::rules::folder_default_name(&taken, &base);
    }
    let used: BTreeSet<String> = taken.iter().map(|name| name.trim().to_lowercase()).collect();
    if !used.contains(CHATS_NAME) {
        return CHATS_NAME.to_string();
    }
    (2u64..)
        .map(|number| format!("{CHATS_NAME}-{number}"))
        .find(|name| !used.contains(name))
        .unwrap_or_else(|| CHATS_NAME.to_string())
}

/// Where a send goes: a machine by id, or a new one for chats.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Destination {
    Machine(String),
    New,
    EnvironmentMismatch,
}

/// Where `send` goes: the machine its first try took while that machine
/// exists (listed, or `stored`: in the App's store but not yet in its list,
/// one made since; before the App's list is `loaded`, it is kept). Otherwise
/// `New`: a new send never takes another machine of the person's. Drops a pin
/// to a machine that is gone, which holds no tab of this send.
pub(crate) fn destination(
    send: &Send,
    pins: &mut Ledger,
    candidates: &[Candidate],
    stored: &[String],
    loaded: bool,
    environment: Option<&str>,
) -> Destination {
    if let Some(pinned) = pins.machine(send) {
        if !loaded
            || candidates.iter().any(|machine| machine.id == pinned)
            || stored.contains(&pinned)
        {
            if candidates
                .iter()
                .any(|vm| vm.id == pinned && vm.conflicts_with_environment(environment))
            {
                return Destination::EnvironmentMismatch;
            }
            return Destination::Machine(pinned);
        }
        pins.forget(send);
    }
    Destination::New
}

impl Candidate {
    pub(super) fn preflight_machine(&self) -> super::preflight::Machine<'_> {
        super::preflight::Machine {
            id: &self.id,
            title: &self.title,
            disk_bytes: self
                .disk_mb
                .and_then(|mb| u64::try_from(mb).ok())
                .map(|mb| mb.saturating_mul(1024 * 1024)),
        }
    }

    /// A pin can predate environment metadata. The app verifies it before copying.
    pub(crate) fn conflicts_with_environment(&self, selected: Option<&str>) -> bool {
        matches!((selected, self.environment.as_deref()), (Some(selected), Some(actual)) if selected != actual)
    }

    pub(crate) fn matches_environment(&self, selected: Option<&str>) -> bool {
        selected.is_none_or(|id| self.environment.as_deref() == Some(id))
    }
}

/// Makes `machine` the workspace `workspace`'s own in `account` when the
/// workspace has none yet and no other workspace of the account has it (a
/// machine serves one workspace). Answers whether it is the
/// workspace's now.
///
/// The first machine a workspace gets stays its own: a retry of an older send
/// never takes the workspace back, and when two first sends of one workspace
/// race (both planned `New` before either pinned), the first pin wins and the
/// later machine keeps only its own send's chat. The binding only records
/// which machine a workspace's first send made (a repick moves it, see
/// `pin`); [`destination`] never hands it to a later send.
pub(crate) fn claim(pins: &mut Ledger, workspace: &str, account: &str, machine: &str) -> bool {
    if let Some(own) = pins.workspace_machine(workspace, account) {
        return own == machine;
    }
    if pins.held_by_another(machine, workspace, account) {
        return false;
    }
    pins.bind(workspace, account, machine);
    true
}

#[cfg(test)]
#[path = "pick_tests.rs"]
mod tests;
