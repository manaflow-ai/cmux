//! Stopping a running turn before a chat move (`transfer_out.rs`).

use std::sync::Arc;

use serde_json::json;

use super::auto_resume::Cut;
use super::{Hub, Session};

impl Hub {
    /// Cuts the running turn `running` off for a move: logs its continuation (`how`), gives it
    /// the head of the queue as a record of its own, and stops the turn. Returns the
    /// continuation's prompt id; None when the turn gets none.
    pub(super) async fn cut_turn_to_move(
        self: &Arc<Self>,
        session: &Arc<Session>,
        running: &str,
        how: Cut,
    ) -> Option<String> {
        let carried = self.log_continuation(session, running, how);
        if let Some(id) = &carried {
            let order: Vec<String> = std::iter::once(id.clone())
                .chain(
                    session
                        .queue
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .iter()
                        .map(|q| q.prompt_id.clone()),
                )
                .collect();
            self.append(session, "mux", "queue_order", json!({"promptId": id, "order": order}));
        }
        match &carried {
            Some(id) => self.cancel_turn_for_replacement(session, running, id).await,
            None => self.cancel_turn(session, running).await,
        }
        carried
    }
}
