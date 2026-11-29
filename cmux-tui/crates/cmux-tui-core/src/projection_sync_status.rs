//! `{"id", "cmd": "projection.sync_status", "name", "paths"?}`: how much of the folder this
//! machine could serve with the Mac gone, from one metadata walk (nothing fetched):
//! `cmux_projection::sync_status::SyncStatus` (`"schema": "cmux.sync-status.v1"`) with this
//! projection as its one tree. `state` is `"ready"` once every byte of the working set (pins, the
//! Mac's warm set, the replay list and this mount's reads, and `paths`) is held here; `full` is
//! the whole folder's progress, its rate and ETA, why its copy paused (`"away"`, `"stopped"`),
//! and `online_only_past_bytes` when the folder will not fit the copy's budget. A daemon older
//! than this answers it unknown, and the caller shows the folder's status as unknown.

use std::sync::PoisonError;

use serde_json::Value;

#[cfg(test)]
use super::SYNC_STATUS;
use super::{Refusal, WayBackLine, projections};

/// [`SYNC_STATUS`] of projection `line.name`, mounted here.
pub(super) fn answer(line: &WayBackLine) -> Result<Value, Refusal> {
    use cmux_projection::sync_status::SyncStatus;
    let projected =
        projections().lock().unwrap_or_else(PoisonError::into_inner).get(&line.name).cloned();
    let Some(projected) = projected else {
        return Err((
            "projection.unknown",
            format!("projection {} is not mounted here", line.name),
        ));
    };
    let Some(overlay) = projected.pins() else {
        return Err(("projection.unavailable", "projected folders mount on Linux only".into()));
    };
    let mut tree = overlay.sync_status(&line.paths);
    tree.name.clone_from(&line.name);
    tree.at = projected.at.display().to_string();
    serde_json::to_value(SyncStatus::of(vec![tree]))
        .map_err(|error| ("projection.io", error.to_string()))
}
