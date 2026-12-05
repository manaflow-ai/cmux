//! A held host refuses a new session that another machine asks for: the one place every remote
//! start passes (`server/remote_guard.rs`), whoever sent it and however it named this host.
//!
//! The registry closes a host to new work with its entry's `hold` or `lanes.accept_new` false
//! (leo-workspace `lane_place.closed_to_new`), and every placer that picks a host skips it
//! (`placement::held`, `--machine auto`). A start that names the host (`new --machine HOST`, the
//! lane-gh broker, a peer forwarding a chat, a hub-relayed start) never asked the pick, so before
//! this it started there anyway: after the GCP hosts were held to drain them (Leo, 2026-11-30:
//! "get off the gcp ones"), new sessions kept landing on them through explicit starts
//! (2026-12-01 census: broker, child and role-timer sessions on gcp lanes 13, 15, 21).
//!
//! What closes a host here: `hold` (as `placement::hold` reads it), `lanes.accept_new` false and
//! `retired`. Not a reservation (its owner starts there) and not `lanes.lane_host` false (a
//! person's own machine, where their phone starts chats). A chat already here goes on: loading,
//! resuming and prompting are not new sessions. A start over this machine's own unix socket is
//! not refused here (its agents' own sub-sessions while it drains).
//!
//! The refusal carries [`REASON`], which an automatic `new` moves on from to the next candidate
//! (`cli/place.rs` `try_next`). The registry is parsed once per change of its file (admission's
//! copy), so a start costs a `stat` whatever the registry's size.

use crate::rpc::RpcError;
use serde_json::{Value, json};

/// The reason the refusal carries in its `data`.
pub const REASON: &str = "remote.host_held";

/// Why `registry` closes the machine named by any of `names` to new sessions at `now_ms`: its
/// `retired`, `hold` or `lanes.accept_new` false. `None`: open, not listed, or no registry.
pub fn closed(registry: Option<&Value>, names: &[&str], now_ms: u64) -> Option<String> {
    let machine = names.iter().find_map(|n| crate::placement::machine(registry, n))?;
    match machine.get("retired") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => {}
        Some(Value::String(s)) if !s.trim().is_empty() => return Some(format!("retired: {s}")),
        Some(_) => return Some("retired".into()),
    }
    if let Some(why) = crate::placement::hold(machine, now_ms) {
        return Some(why);
    }
    let lanes = machine.get("lanes");
    if lanes.and_then(|l| l.get("accept_new")) == Some(&Value::Bool(false)) {
        let why = lanes.and_then(|l| l.get("accept_new_why")).and_then(Value::as_str);
        return Some(match why.map(str::trim).filter(|s| !s.is_empty()) {
            Some(why) => format!("draining: {why}"),
            None => "draining (lanes.accept_new false)".into(),
        });
    }
    None
}

/// The refusal for a new session on `host`, closed for `why`: what to do instead and how the host
/// reopens.
pub fn refusal(host: &str, why: &str) -> RpcError {
    RpcError::new(
        -32000,
        format!(
            "{host} takes no new sessions: the fleet registry closes it ({why}). Start it with \
             `--machine auto` (or name an open host); chats already on {host} go on. To reopen it, \
             remove its `hold` and `lanes.accept_new: false` in leo-workspace \
             machines/fleet/machines/{host}.json"
        ),
    )
    .with_data(json!({"reason": REASON, "host": host, "why": why}))
}

/// Why this machine is closed to new sessions now: `closed` against the registry this daemon
/// reads (`hub::agent_vm::registry_now`, parsed again only when its file changed), for the
/// machine admission takes it for (`hub::admission::machine_of`: `FLEET_ORIGIN`, else its host
/// name, an alias or an origin's hostname), else for its mesh name.
pub fn here() -> Option<String> {
    let registry = crate::hub::agent_vm::registry_now()?;
    let origin = std::env::var("FLEET_ORIGIN").ok();
    let me = crate::hub::admission::machine_of(
        &registry,
        origin.as_deref(),
        crate::hub::host_label(),
    );
    // Else its mesh name (`pairing::machine_name`), what its peers list it by.
    let mesh = crate::pairing::machine_name();
    let names: Vec<&str> = me.as_deref().into_iter().chain([mesh.as_str()]).collect();
    closed(Some(&registry), &names, crate::store::now_ms())
}

/// `refusal` for a new session here when this machine is closed (`here`).
pub fn check_here() -> Result<(), RpcError> {
    match here() {
        Some(why) => Err(refusal(crate::hub::host_label(), &why)),
        None => Ok(()),
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "held_here_tests.rs"]
mod tests;
