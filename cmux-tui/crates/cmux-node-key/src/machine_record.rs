//! The parts of a home's machine credential (`machine-credential.json`) the node key's copy
//! check reads: which box the record was joined or settled on. A copy of the rules acpmux's
//! `machine_record` applied, kept when acpmux was removed so a home copied from another box is
//! still never served here. Nothing here writes the record.

use std::path::Path;

use serde::Deserialize;

use crate::host_fingerprint;

const CREDENTIAL_FILE: &str = "machine-credential.json";

/// The fields of a machine credential the copy check reads.
#[derive(Clone, Default, Deserialize)]
pub(crate) struct MachineCredential {
    #[serde(default)]
    revoked: bool,
    #[serde(default)]
    host_fingerprint: Option<String>,
    #[serde(default)]
    cloned: bool,
    #[serde(default)]
    cloned_on: Option<String>,
}

fn load_at(home: &Path) -> Option<MachineCredential> {
    let bytes = std::fs::read(home.join(CREDENTIAL_FILE)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// What a record read from `home` is to the box whose fingerprint is `current`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CopyState {
    /// Joined here, or nothing to compare.
    Own,
    /// Copied from another box and settled on this one.
    SettledHere,
    /// Copied and not settled here: the node key in `home` is another box's.
    Unsettled,
}

fn other_box(home: &Path, stamp: Option<&str>, current: Option<&str>) -> bool {
    matches!((stamp, current), (Some(then), Some(here)) if !host_fingerprint::same_box(home, then, here))
}

fn copy_state(home: &Path, record: &MachineCredential, current: Option<&str>) -> CopyState {
    if record.cloned {
        if other_box(home, record.cloned_on.as_deref(), current) {
            CopyState::Unsettled
        } else {
            CopyState::SettledHere
        }
    } else if other_box(home, record.host_fingerprint.as_deref(), current) {
        CopyState::Unsettled
    } else {
        CopyState::Own
    }
}

/// The box a join pending in `home` was proposed on (`machine-join.pending.json`).
fn pending_made_on(home: &Path) -> Option<Option<String>> {
    let file = crate::state::private_state_file(&home.join("machine-join.pending.json")).ok()?;
    let pending: serde_json::Value = serde_json::from_reader(std::io::BufReader::new(file)).ok()?;
    Some(pending.get("host_fingerprint").and_then(|made| made.as_str()).map(str::to_owned))
}

fn home_copy_state(
    home: &Path,
    record: Option<&MachineCredential>,
    current: Option<&str>,
) -> CopyState {
    let by_record = record.map_or(CopyState::Own, |record| copy_state(home, record, current));
    if by_record != CopyState::Unsettled
        && pending_made_on(home).is_some_and(|made| other_box(home, made.as_deref(), current))
    {
        return CopyState::Unsettled;
    }
    by_record
}

/// [`home_copy_state`], recording a copy not settled here (`record_copied_public_key`) before it
/// answers; the key recorded is the one read before the evidence.
fn settle_evidence(
    home: &Path,
    record: Option<&MachineCredential>,
    current: Option<&str>,
) -> CopyState {
    let key = crate::public_key_at(home);
    let state = home_copy_state(home, record, current);
    if state != CopyState::Unsettled {
        return state;
    }
    let again = load_at(home);
    if let Some(key) = key
        && home_copy_state(home, again.as_ref().or(record), current) == CopyState::Unsettled
        && let Err(e) = crate::record_copied_public_key(home, &key)
    {
        eprintln!("cmux: could not record the copied node key: {e:#}");
    }
    state
}

/// Whether the node key now in `home` is another box's.
pub(crate) fn node_key_copied_at(home: &Path) -> bool {
    let current = host_fingerprint::current();
    let record = load_at(home);
    settle_evidence(home, record.as_ref(), current.as_deref()) == CopyState::Unsettled
        || crate::serves_copied_key(home)
}

/// Whether `home`'s machine record provably belongs to this box.
pub(crate) fn record_own_here(home: &Path) -> bool {
    let Some(current) = host_fingerprint::current() else { return false };
    let Some(record) = load_at(home) else { return false };
    let stamped =
        if record.cloned { record.cloned_on.is_some() } else { record.host_fingerprint.is_some() };
    !record.revoked
        && stamped
        && home_copy_state(home, Some(&record), Some(&current)) != CopyState::Unsettled
}

/// Whether the node key in `home` is provably this box's own.
pub(crate) fn node_key_own_at(home: &Path) -> bool {
    let current = host_fingerprint::current();
    let Some(record) = load_at(home) else { return false };
    !record.revoked
        && home_copy_state(home, Some(&record), current.as_deref()) != CopyState::Unsettled
        && !crate::serves_copied_key(home)
}
