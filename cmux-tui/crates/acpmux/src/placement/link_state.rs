//! Whether a machine or its peer link is up for new work: the registry's `status` words, a peer
//! row's link, a machine only the mesh hub reaches.

use serde_json::Value;

/// The `status` words that say a machine is off for now: leo-workspace's host_state.py reads an
/// `idle-stopped` one (and a `retired` one) as stopped, and reach and the stall reconciler skip it.
/// `retiring` is still up.
const STOPPED: [&str; 6] = ["idle-stopped", "stopped", "paused", "retired", "restarting", "stale"];

/// Why a machine's registry `status` keeps new work off it: it starts with one of `STOPPED`
/// (any case). It holds even while its peer link reads connected: a link that comes back for a
/// moment says nothing about whether the VM stays up, and a start forwarded to it was refused
/// with only an ssh hint. Deleting the status line, as the registry asks once it is started for
/// good, lets it take work again.
pub(crate) fn stopped(machine: &Value) -> Option<String> {
    let status = machine.get("status")?.as_str()?.trim().to_ascii_lowercase();
    let word = STOPPED.iter().find(|w| status.starts_with(**w))?;
    Some(format!("{word} (its fleet-registry.json status)"))
}

/// Why a peer row (`Hub::peers`, `peer.rs` `summary`) is no candidate now: its link is not up.
/// Both its `connected` flag and its live `state` must say up (`degraded` is slow, not gone), so
/// a flag left set while the link reconnects never makes it one. `None`: it is a candidate.
///
/// A machine only the mesh hub lists (`via: "hub"`, `mesh_book_hosts`) is one: its health comes
/// through the hub (`hub/hub_health.rs`), and a session placed there starts through the hub's
/// start relay (`server/mesh_control_send.rs` `start_through_hub`), as `acpmux session start
/// --machine` does. Until 2026-11-24 it never was (a pick of it failed with `no peer "HOST"`),
/// and on a lane VM, where every fleet host was hub-only, `machine pick` refused them all. A
/// caller that needs a direct link (a move over ssh, the app's machine list) asks [`link_down`].
pub fn peer_down(row: &Value) -> Option<String> {
    if row.get("outdated").and_then(Value::as_bool) == Some(true) {
        return Some("outdated peer build (stale disk copy)".into());
    }
    let state = row.get("state").and_then(Value::as_str);
    let flag = row.get("connected").and_then(Value::as_bool) == Some(true);
    let up = flag && state.is_none_or(|s| matches!(s, "connected" | "degraded"));
    (!up).then(|| format!("not connected ({})", state.unwrap_or("down")))
}

/// [`peer_down`] for a caller that reaches the machine over a direct link only: a machine only
/// the mesh hub lists is never one ([`hub_only`] says why).
pub fn link_down(row: &Value) -> Option<String> {
    if row.get("via").and_then(Value::as_str) == Some("hub")
        && row.get("outdated").and_then(Value::as_bool) != Some(true)
    {
        let name = row.get("name").and_then(Value::as_str).unwrap_or("HOST");
        return Some(hub_only(name));
    }
    peer_down(row)
}

/// Why a machine only the mesh hub reaches takes no placed work, and the two ways to start there.
pub fn hub_only(name: &str) -> String {
    format!(
        "only the mesh hub reaches it, and a new session starts only over a direct link: \
         `acpmux machine add {name}` links it, or start the session from a machine linked to it"
    )
}
