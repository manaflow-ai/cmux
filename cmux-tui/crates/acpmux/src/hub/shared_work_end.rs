//! Ending what a chat still does in a Codex app-server it shares with other chats, before its
//! agent is ended (`codex_app_server/end_work.rs`): the server outlives the agent, and so would the
//! chat's turn and the commands it left open. The other chats of that server go on.

use std::time::Duration;

use serde_json::json;

use super::{Hub, Session};
use crate::agent::ChildAgent;
use crate::codex_app_server::{END_TERMINALS, END_TURNS, is_profile_launch};

/// How long each of the two requests may take: Codex ended a turn in under 100 ms (0.180).
const ANSWER_WITHIN: Duration = Duration::from_secs(5);

/// What the chat says when either was not confirmed.
const MAY_RUN_ON: &str =
    "Something this chat started may still be running: Codex did not confirm that it ended.";

impl Hub {
    /// Ends what the chat still does in a server it shares, then its agent. Bounded: a host whose
    /// link stopped reading never answers the terminate; the caller then ends it by its nonce
    /// (review 27 of #23322).
    pub(super) async fn end_agent_and_shared_work(&self, session: &Session, child: &ChildAgent) {
        self.end_shared_work(session, child).await;
        let grace = crate::hub::shutdown::SHUTDOWN_GRACE;
        if tokio::time::timeout(grace * 2, child.terminate(grace)).await.is_err() {
            tracing::warn!(session = %session.id, "its agent did not end in time; its host is ended");
        }
    }

    /// Ends the chat's turns, then the commands they left open. What did not answer in time or was
    /// refused may still run: the chat says so in a line of its own, and the agent is ended all
    /// the same.
    async fn end_shared_work(&self, session: &Session, child: &ChildAgent) {
        if !session.read_meta(|m| is_profile_launch(&m.harness_argv)) {
            return;
        }
        let mut left = Vec::new();
        for (work, method) in [("turns", END_TURNS), ("commands", END_TERMINALS)] {
            let why = match child.request_within(method, json!({}), ANSWER_WITHIN).await {
                Some(Ok(_)) => continue,
                Some(Err(e)) => e.message,
                None => format!("no answer within {} s", ANSWER_WITHIN.as_secs()),
            };
            tracing::warn!(session = %session.id, work, "the chat's work in its Codex server may run on: {why}");
            left.push(json!({"work": work, "why": why}));
        }
        if !left.is_empty() {
            let said = json!({"text": MAY_RUN_ON, "source": "agent-end", "left": left});
            self.append(session, "mux", crate::server::methods::host_notice::KIND, said);
        }
    }
}
