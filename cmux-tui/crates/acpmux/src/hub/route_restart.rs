//! Part of `Hub`; see `hub/mod.rs`. The restart a route switch asks for (`route_switch.rs`): when the
//! agent may restart on its new account, and the restart itself.

use super::*;

impl Hub {
    pub(in crate::hub) fn route_child_is_idle(&self, session: &Session) -> bool {
        // A confirmed switch ends whatever runs below the chat; only the turn (being cancelled) is
        // waited for. Not a compaction: a Stop leaves `compacting` set until the next turn starts
        // (`turns.rs` `start_turn`), so waiting for it ran that turn on the old account. One cut
        // short leaves the conversation as it was.
        if session.route_switch_stops_work.load(Ordering::SeqCst) {
            return session.turn().is_none();
        }
        session.turn().is_none()
            && !session.harness_turn.load(Ordering::SeqCst)
            && !session.compacting.load(Ordering::SeqCst)
            && session.asks_in_flight.load(Ordering::SeqCst) == 0
            && session.pending_permissions().is_empty()
            && !self.holds_work_below(session)
    }

    /// Restart the harness on its current binding and resume the same agent
    /// session; the new process starts now (prewarm), so the next prompt does
    /// not wait for it.
    pub(in crate::hub) async fn restart_on_route(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) -> Result<(), RpcError> {
        // A shutdown began: no agent starts here any more, and the one it left running is the
        // next daemon's to adopt (`shutdown.rs`). The binding is written; nothing moved yet.
        if self.shutting_down() {
            return Err(crate::hub::shutdown::shutting_down_error());
        }
        {
            let _spawn = self.spawn_lease(session).await;
            if session.read_meta(crate::hub::credentials::claude_login_needs_restart) {
                if !self.end_previous_claude_host(session).await? {
                    return Ok(());
                }
            } else {
                if session.route_switch.load(Ordering::SeqCst) && !self.route_child_is_idle(session)
                {
                    return Ok(());
                }
                Self::take_route_switch(session);
                if session.child.lock().await.is_none() {
                    return Ok(());
                }
                self.detach_child(session).await;
            }
        }
        self.child_for(session).await.map(|_| ())
    }

    /// Takes a pending restart, and with it whether it may end the work below the chat: one
    /// switch's confirmation never carries over to a later restart. Whether one was pending.
    pub(in crate::hub) fn take_route_switch(session: &Session) -> bool {
        if session.route_switch_stops_work.swap(false, Ordering::SeqCst) {
            // Whatever compaction ran ends with its agent.
            session.compacting.store(false, Ordering::SeqCst);
        }
        session.route_switch.swap(false, Ordering::SeqCst)
    }

    /// Defer a route switch or harness update at turn end while its child still hosts work.
    /// The quiet reaper can take over once the work ends, or a later turn can finish the switch.
    pub(in crate::hub) fn restart_waits_for_work_below(
        self: &Arc<Self>,
        session: &Session,
    ) -> bool {
        if session.route_switch_stops_work.load(Ordering::SeqCst) || !self.holds_work_below(session)
        {
            return false;
        }
        tracing::info!(
            session = %session.id,
            "a restart left for the turn's end waits: work runs below it; it restarts once quiet"
        );
        self.respawn_when_quiet(session);
        true
    }
}

/// Resolves the inherited route when a chat clears its explicit chat override (`routeId: null`):
/// workspace binding, else family binding, else global binding.
pub(in crate::hub) fn inherited_route_id(
    state: &std::path::Path,
    meta: &crate::store::SessionMeta,
    family: &str,
) -> Option<String> {
    let bindings = crate::routes::bindings(state);
    let workspace = meta.session_env.get("CMUX_WORKSPACE_ID").map(String::as_str);
    workspace
        .and_then(|w| bindings.workspaces.get(w))
        .or_else(|| bindings.families.get(family))
        .or(bindings.global.as_ref())
        .cloned()
}

/// Converts a route check error, attaching `data.targetRouteId` when the error is
/// `AccountHomeMismatch` so callers that fall back to `acp.session.fork` know the exact resolved
/// target route (including when clearing a chat override inherits a workspace/family/global
/// default rather than the built-in CLI login).
pub(in crate::hub) fn home_mismatch_route_error(
    e: &crate::routes::RouteError,
    target_route_id: Option<&str>,
) -> RpcError {
    let mut err = super::route_error(e);
    if matches!(e, crate::routes::RouteError::AccountHomeMismatch(_))
        && let Some(obj) = err.data.as_mut().and_then(Value::as_object_mut)
    {
        obj.insert(
            "targetRouteId".into(),
            target_route_id.map_or(Value::Null, |id| Value::String(id.to_owned())),
        );
    }
    err
}
