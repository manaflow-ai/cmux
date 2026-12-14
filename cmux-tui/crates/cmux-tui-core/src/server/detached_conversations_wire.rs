//! Raw protocol handlers for detached conversations
//! (`detached-conversations-v1`, state/detached_conversations.rs):
//! `new-detached-conversation` and `detached-conversation`, and the one
//! lookup the agent-session verbs use to reach a chat by its surface, a chat
//! tab of this store or a detached conversation.
//!
//! Only a trusted carrier (a local unix client, or the signed Native owner
//! dial) makes or reads one, as `agent-session-start` requires; never a
//! remote relay, teammate or link guest.

use super::*;
#[cfg(unix)]
use crate::server::native_owner::MuxNativeOwnerExt;
#[cfg(unix)]
use crate::state::conversation_tabs_store::ConversationTabRecord;
#[cfg(unix)]
use crate::state::detached_conversations::StoredDetachedConversation;

pub(crate) const DETACHED_CONVERSATIONS_CAPABILITY: &str = "detached-conversations-v1";

/// `new-detached-conversation {id, harness?}`.
#[derive(Deserialize)]
pub(super) struct NewParams {
    /// The client-minted id: 32 lowercase hex digits.
    id: String,
    #[serde(default)]
    harness: Option<String>,
}

/// `detached-conversation {id}`.
#[derive(Deserialize)]
pub(super) struct GetParams {
    id: String,
}

fn require_carrier(mux: &Mux, client: u64) -> anyhow::Result<()> {
    #[cfg(unix)]
    let allowed = mux.agent_carrier_allowed(client);
    // Agent chats attach only over a unix carrier.
    #[cfg(not(unix))]
    let allowed = {
        let _ = (mux, client);
        false
    };
    anyhow::ensure!(allowed, "forbidden: detached conversations are for a trusted local client");
    Ok(())
}

/// `{id, surface, session: null, harness, replayed}`; the same id again
/// answers the conversation it made, with `replayed: true`.
pub(super) fn create(mux: &Arc<Mux>, client: u64, params: NewParams) -> anyhow::Result<Value> {
    require_carrier(mux, client)?;
    let (conversation, replayed) =
        mux.new_detached_conversation(&params.id, params.harness.as_deref())?;
    let mut wire = conversation.wire();
    wire.set("replayed", json!(replayed));
    Ok(wire)
}

/// `{id, surface, session, harness}`; an unknown id is an error.
pub(super) fn get(mux: &Arc<Mux>, client: u64, params: GetParams) -> anyhow::Result<Value> {
    require_carrier(mux, client)?;
    let conversation = mux
        .detached_conversation(&params.id)?
        .ok_or_else(|| anyhow::anyhow!("detached conversation {} not found", params.id))?;
    Ok(conversation.wire())
}

#[cfg(unix)]
/// The agent chat at `surface`: a detached conversation as an agent session
/// of this store (its session once bound), else a conversation tab's record.
pub(super) fn agent_record_of(mux: &Mux, surface: SurfaceId) -> Option<ConversationTabRecord> {
    if let Some(detached) = mux.detached_conversation_at(surface) {
        return Some(ConversationTabRecord::AgentSession {
            host: agent_session_attach::agent_session_start::store_host(mux),
            session: detached.session().map(str::to_string),
            harness: detached.harness().map(str::to_string),
            host_name: None,
        });
    }
    let runtime = mux.surface(surface)?;
    mux.conversation_tab_of(&runtime)
}

#[cfg(unix)]
impl Mux {
    /// Bind a started chat's session to the chat at `surface`: a pending
    /// detached conversation (Pending -> Bound) or a chat tab
    /// (`bind-conversation-tab-session` with expected null). Answers the
    /// record and whether it changed nothing.
    pub(crate) fn bind_started_chat(
        &self,
        actor: &crate::Actor,
        surface: SurfaceId,
        session: &str,
        harness: Option<&str>,
    ) -> anyhow::Result<(ConversationTabRecord, bool)> {
        let Some(detached) = self.detached_conversation_at(surface) else {
            return self.bind_conversation_tab_session_as(actor, surface, session, None, harness);
        };
        let StoredDetachedConversation::Pending(_) = detached else {
            anyhow::bail!("detached conversation at {surface} is bound already");
        };
        let bound =
            self.bind_detached_conversation(surface, session, harness)?.ok_or_else(|| {
                anyhow::anyhow!("detached conversation at {surface} is bound already")
            })?;
        let record = ConversationTabRecord::AgentSession {
            host: agent_session_attach::agent_session_start::store_host(self),
            session: Some(bound.session().to_string()),
            harness: bound.harness().map(str::to_string),
            host_name: None,
        };
        Ok((record, false))
    }
}

#[cfg(all(test, unix))]
#[path = "detached_conversations_tests.rs"]
mod tests;
