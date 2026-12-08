//! Part of `Hub`; see `hub/mod.rs`. A running `agy` keeps the sign-in it started with in memory
//! and refreshes it there, so a chat whose agent started on another Google account than the one
//! `agy_pin.rs` chose keeps that account (and its empty quota) until the agent restarts. Each such
//! chat restarts once quiet and resumes its conversation (ACP `session/load`), as a changed
//! profile does (`profile_respawn.rs`); a busy one waits for its turn to end.

use super::*;

impl Hub {
    /// Restarts each live Antigravity chat whose agent started on another account than `account`.
    pub(crate) async fn respawn_agy_off_account(self: &Arc<Self>, account: &str) -> usize {
        let mut marked = 0;
        for session in self.sessions() {
            if !crate::agy_pin::started_elsewhere(&session.id, account) {
                continue;
            }
            if session.child.lock().await.is_none() {
                continue;
            }
            tracing::info!(session = %session.id, %account, "agy account moved: restarting the chat's agent when quiet");
            if !self.end_quiet_stale(&session, "agy-account-moved", None).await {
                self.respawn_when_quiet_required(&session);
            }
            marked += 1;
        }
        marked
    }

    /// Starts the account guard (`agy_pin::run`, off unless `antigravityAccount` is set) and
    /// follows the account it chooses, both for the hub's life (its scope).
    pub(crate) fn spawn_agy_account_follow(self: &Arc<Self>) {
        let guard = crate::agy_pin::run(crate::config::home());
        self.scope.spawn_until_cancelled("agy-account-guard", guard);
        let weak = Arc::downgrade(self);
        let mut chosen = crate::agy_pin::chosen();
        self.scope.spawn_until_cancelled("agy-account-follow", async move {
            while chosen.changed().await.is_ok() {
                let Some(account) = chosen.borrow_and_update().clone() else { continue };
                let Some(hub) = weak.upgrade() else { return };
                hub.respawn_agy_off_account(&account).await;
            }
        });
    }
}
