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
        let mut buf = [0u8; 20];
        let mut pos = buf.len();
        let mut n = machine.tab_list_revision;
        loop {
            pos = pos.saturating_sub(1);
            if let Some(slot) = buf.get_mut(pos) {
                *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
            }
            n /= 10;
            if n == 0 {
                break;
            }
        }
        let digits = buf.get(pos..).unwrap_or_default();
        let mut header = String::with_capacity(
            machine.machine.len().saturating_add(1).saturating_add(digits.len()),
        );
        header.push_str(&machine.machine);
        header.push(':');
        if let Ok(s) = std::str::from_utf8(digits) {
            header.push_str(s);
        }
        parts.push(header);
        parts.extend(machine.closed.iter().cloned());
    }
    parts
}

#[inline]
fn matches_machine_revision(slot: &str, machine: &str, revision: u64) -> bool {
    let Some(rest) = slot.strip_prefix(machine).and_then(|s| s.strip_prefix(':')) else {
        return false;
    };
    let bytes = rest.as_bytes();
    if bytes.is_empty() || bytes.len() > 20 {
        return false;
    }
    // Reject leading zeros (except "0" itself) so decimal string equality is exact.
    if bytes.len() > 1 && bytes.first() == Some(&b'0') {
        return false;
    }
    let mut parsed = 0u64;
    for &b in bytes {
        if !b.is_ascii_digit() {
            return false;
        }
        let Some(next) =
            parsed.checked_mul(10).and_then(|v| v.checked_add(u64::from(b.saturating_sub(b'0'))))
        else {
            return false;
        };
        parsed = next;
    }
    parsed == revision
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
