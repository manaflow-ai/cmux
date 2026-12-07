//! Thread-safe `ConversationManager` holding durable conversation state, ephemeral typing/drafts,
//! `op_id` deduplication, `home-inbox` change logs, and broadcast event stream.

use crate::dispatch;
use crate::store::ConversationStoreInner;
use crate::types::{ConversationWireEvent, InboxState};
use cmux_conversation::HomeChangeLog;
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::sync::Mutex;
use std::time::Instant;
use tokio::sync::broadcast;

pub(crate) const MAX_INBOX_ONCE_ENTRIES: usize = 1024;
pub(crate) const MAX_HOME_CHANGE_LOGS: usize = 16;
pub(crate) const DRAFT_BURST: u32 = 10;
pub(crate) const DRAFT_REFILL_MS: u64 = 100;

/// Per-connection context passed when dispatching a conversation command.
#[derive(Debug, Clone)]
pub struct ConversationCommandContext<'a> {
    pub client_id: u64,
    pub principal: &'a str,
    pub is_unix: bool,
}

/// Outcome of dispatching a v12 conversation command.
#[derive(Debug)]
pub struct ConversationV12Outcome {
    pub reply: Value,
    /// Set by `conversation-bind` on success so the connection updates its principal.
    pub bound_principal: Option<String>,
}

#[derive(Debug, Default)]
pub(crate) struct EphemeralState {
    /// `(conversation_id, participant) -> set of client_ids holding typing=true`.
    pub(crate) typing: HashMap<(String, String), HashSet<u64>>,
    /// `(conversation_id, participant, turn) -> last accepted seq`.
    pub(crate) draft_seqs: HashMap<(String, String, String), u64>,
    /// `(conversation_id, participant) -> (tokens, last_refill)`.
    pub(crate) draft_rate: HashMap<(String, String), (u32, Instant)>,
    /// Bounded LRU cache for `conversation-inbox-op` `op_id` deduplication.
    pub(crate) inbox_once: HashMap<String, (String, Value)>,
    pub(crate) inbox_once_order: VecDeque<String>,
    /// Per-principal `home-inbox` `since` change logs (bounded to 16 principals).
    pub(crate) home_logs: HashMap<String, HomeChangeLog>,
    pub(crate) home_log_order: VecDeque<String>,
}

/// Thread-safe local conversation owner backing `cmuxd v2`.
#[derive(Debug)]
pub struct ConversationManager {
    pub(crate) store: Mutex<ConversationStoreInner>,
    pub(crate) ephemeral: Mutex<EphemeralState>,
    pub(crate) events: broadcast::Sender<ConversationWireEvent>,
}

impl ConversationManager {
    pub fn open(state_dir: Option<&Path>) -> Self {
        let (events, _) = broadcast::channel(512);
        Self {
            store: Mutex::new(ConversationStoreInner::open(state_dir)),
            ephemeral: Mutex::new(EphemeralState::default()),
            events,
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<ConversationWireEvent> {
        self.events.subscribe()
    }

    pub fn flush(&self) {
        self.store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .persist();
    }

    /// Clear any typing indicators held by `client_id` on disconnect.
    pub fn disconnect_client(&self, client_id: u64) {
        let mut cleared = Vec::new();
        {
            let mut eph = self.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
            eph.typing.retain(|(conv, participant), clients| {
                if clients.remove(&client_id) && clients.is_empty() {
                    cleared.push((conv.clone(), participant.clone()));
                    false
                } else {
                    !clients.is_empty()
                }
            });
        }
        for (conversation, participant) in cleared {
            let _ = self.events.send(ConversationWireEvent::Typing {
                conversation,
                participant,
                on: false,
            });
        }
    }

    /// Returns true if `cmd` is a conversation / home-inbox v12 command handled by this manager.
    pub fn handles_v12_cmd(cmd: &str) -> bool {
        matches!(
            cmd,
            "conversation-list"
                | "conversation-create"
                | "conversation-snapshot"
                | "conversation-history"
                | "conversation-op"
                | "conversation-typing"
                | "conversation-thread"
                | "conversation-link-resolve"
                | "conversation-search"
                | "conversation-draft"
                | "conversation-inbox-op"
                | "home-inbox"
                | "conversation-agent-token"
                | "conversation-bind"
                | "conversation-import"
        )
    }

    /// Returns true if `op` is a `cmux.protocol/2` conversation operation handled by this manager.
    pub fn handles_v2_op(op: &str) -> bool {
        matches!(
            op,
            "conversation.list"
                | "conversation.get"
                | "conversation.history"
                | "conversation.search"
                | "conversation.send"
                | "conversation.typing"
                | "conversation.draft"
        )
    }

    /// Dispatch a v12 conversation command and return the wire reply (`ok: true/false`).
    pub fn dispatch_v12(
        &self,
        ctx: &ConversationCommandContext<'_>,
        cmd: &str,
        msg: &Value,
    ) -> ConversationV12Outcome {
        dispatch::dispatch_v12(self, ctx, cmd, msg)
    }

    /// Dispatch a `cmux.protocol/2` conversation operation.
    pub fn dispatch_v2(
        &self,
        ctx: &ConversationCommandContext<'_>,
        id: Value,
        op: &str,
        params: &Value,
    ) -> Value {
        dispatch::dispatch_v2(self, ctx, id, op, params)
    }

    /// Format a `ConversationWireEvent` into the JSON frame for a subscribed client, respecting
    /// principal-scoping (`conversation-inbox-changed`) and opt-in capabilities (`conversation-draft`).
    pub fn format_event_for_subscriber(
        ev: &ConversationWireEvent,
        principal: &str,
        wants_draft_events: bool,
    ) -> Option<Value> {
        match ev {
            ConversationWireEvent::Changed {
                conversation,
                rev,
                transaction,
                change,
            } => Some(serde_json::json!({
                "event": "conversation-changed",
                "conversation": conversation,
                "rev": rev,
                "transaction": transaction,
                "change": change,
            })),
            ConversationWireEvent::Typing {
                conversation,
                participant,
                on,
            } => Some(serde_json::json!({
                "event": "conversation-typing",
                "conversation": conversation,
                "participant": participant,
                "on": on,
            })),
            ConversationWireEvent::Inbox {
                conversation,
                participant,
                state,
            } => (participant == principal)
                .then(|| format_inbox_event(conversation, participant, *state)),
            ConversationWireEvent::Draft {
                conversation,
                participant,
                item,
            } => wants_draft_events.then(|| {
                serde_json::json!({
                    "event": "conversation-draft",
                    "conversation": conversation,
                    "participant": participant,
                    "item": item,
                })
            }),
            ConversationWireEvent::UnbindParticipant { .. } => None,
        }
    }

    pub(crate) fn clear_typing_for_participant(&self, conv_id: &str, actor: &str) {
        let had = {
            let mut eph = self.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
            eph.typing
                .remove(&(conv_id.to_string(), actor.to_string()))
                .is_some()
        };
        if had {
            let _ = self.events.send(ConversationWireEvent::Typing {
                conversation: conv_id.to_string(),
                participant: actor.to_string(),
                on: false,
            });
        }
    }

    pub(crate) fn typing_in_conversation(&self, conv_id: &str) -> Vec<String> {
        let eph = self.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        let mut out: Vec<String> = eph
            .typing
            .keys()
            .filter(|(c, _)| c == conv_id)
            .map(|(_, p)| p.clone())
            .collect();
        out.sort();
        out
    }

    pub(crate) fn all_typing_map(&self) -> HashMap<String, Vec<String>> {
        let eph = self.ephemeral.lock().unwrap_or_else(|e| e.into_inner());
        let mut map: HashMap<String, Vec<String>> = HashMap::new();
        for (conv, participant) in eph.typing.keys() {
            map.entry(conv.clone())
                .or_default()
                .push(participant.clone());
        }
        for v in map.values_mut() {
            v.sort();
        }
        map
    }
}

fn format_inbox_event(conversation: &str, participant: &str, state: InboxState) -> Value {
    let mut ev = serde_json::json!({
        "event": "conversation-inbox-changed",
        "conversation": conversation,
        "participant": participant,
        "pinned": state.pinned,
        "marked_unread": state.marked_unread,
    });
    if let Some(pos) = state.pin_position
        && let Some(map) = ev.as_object_mut()
    {
        map.insert("pin_position".into(), Value::from(pos));
    }
    ev
}
