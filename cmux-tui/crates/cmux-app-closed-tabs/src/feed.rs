//! What the closed tabs feed watches (`ClosedTabsFeed.signature(of:)`): it bumps its change
//! counter whenever this signature changes, so Search Tabs and the control snapshot read the
//! mirrored tabs and the closed list together. O(machines) plus the closed ids.

use serde::{Deserialize, Serialize};

/// One machine's daemon as the feed reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct FeedMachine {
    /// Its machine id (`DaemonService.machineID`).
    pub machine: String,
    /// Its store's connection is `.connected`.
    pub connected: bool,
    /// Its store loaded its first snapshot (`DaemonStore.isLoaded`).
    pub loaded: bool,
    /// Bumped once per apply that changes its tabs, their panes or order
    /// (`DaemonStore.tabListRevision`).
    pub tab_list_revision: u64,
    /// Its mirrored closed item ids, in the daemon's order (`DaemonStore.closedItems`).
    pub closed: Vec<String>,
}

/// The signature: for each connected, loaded machine in order, `machine:revision` and then its
/// closed item ids. A machine that is not connected or not loaded adds nothing.
pub fn signature(machines: &[FeedMachine]) -> Vec<String> {
    let total: usize = machines
        .iter()
        .filter(|machine| machine.connected && machine.loaded)
        .map(|machine| 1 + machine.closed.len())
        .sum();
    let mut parts = Vec::with_capacity(total);
    for machine in machines.iter().filter(|machine| machine.connected && machine.loaded) {
        parts.push(format!("{}:{}", machine.machine, machine.tab_list_revision));
        parts.extend(machine.closed.iter().cloned());
    }
    parts
}

#[inline]
fn matches_machine_revision(slot: &str, machine: &str, revision: u64) -> bool {
    let Some(rest) = slot.strip_prefix(machine).and_then(|s| s.strip_prefix(':')) else {
        return false;
    };
    if rest.is_empty() || rest.len() > 20 {
        return false;
    }
    // Reject leading zeros (except "0" itself) so decimal string equality is exact.
    if (rest.len() > 1 && rest.starts_with('0')) || !rest.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    rest.parse::<u64>().ok() == Some(revision)
}

/// Whether the feed bumps: the signature changed since the last one it saw.
pub fn changed(previous: &[String], machines: &[FeedMachine]) -> bool {
    let mut offset = 0usize;
    for machine in machines {
        if !machine.connected || !machine.loaded {
            continue;
        }
        let Some(header) = previous.get(offset) else {
            return true;
        };
        if !matches_machine_revision(header, &machine.machine, machine.tab_list_revision) {
            return true;
        }
        offset += 1;
        let end = offset.saturating_add(machine.closed.len());
        if previous.get(offset..end) != Some(machine.closed.as_slice()) {
            return true;
        }
        offset = end;
    }
    offset != previous.len()
}
