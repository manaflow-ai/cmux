use super::*;

/// An event the local conversation owner publishes after a commit
/// (`conversation-changed`) or for a typing indicator (`conversation-typing`).
#[derive(Debug, Clone)]
pub enum ConversationEvent {
    /// One committed op; `rev` increases by exactly one per committed op.
    Changed { conversation: String, rev: u64, transaction: Option<Arc<str>>, change: Value },
    /// A participant started or stopped typing. Never stored or replayed.
    Typing { conversation: String, participant: String, on: bool },
    /// An agent's live reply text (`conversation.draft`): the v2
    /// `conversation.events` item, delivered only on that stream (never on
    /// the raw subscribe stream or the remote relay). Never stored.
    Draft { conversation: String, participant: String, item: Value },
    /// A participant's own list state of one conversation changed (a pin, a
    /// "marked unread"; `conversation-inbox-state-v1`). Not conversation
    /// state: no rev, and `subscribe` delivers it only to connections whose
    /// principal is `participant` (never the remote relay or
    /// `conversation.events`).
    Inbox {
        conversation: String,
        participant: String,
        pinned: bool,
        pin_position: Option<u64>,
        marked_unread: bool,
    },
    /// An agent's run changed (`conversation-run-append`,
    /// `conversation-runs-v1`): the run after the append and the steps it
    /// wrote. Not a conversation change (no rev); `subscribe` delivers it
    /// only to a connection that echoed `conversation-runs-v1` in
    /// `set-client-info` (never the remote relay or `conversation.events`).
    Run { conversation: String, run: Value, steps: Vec<Value> },
    /// A live frame of a running run (`step.delta` or `run.activity`,
    /// `chief-live-v1`): never stored; `subscribe` delivers it only to a
    /// connection that echoed the capability in `set-client-info` (never the
    /// remote relay or `conversation.events`).
    Live { conversation: String, frame: Value },
    /// A participant's avatar changed (`participant-avatars-v1`): the stored
    /// reference, or none. Not conversation state (no conversation, no rev);
    /// `subscribe` delivers it only to a connection that echoed the
    /// capability in `set-client-info` (never the remote relay or
    /// `conversation.events`).
    Avatar { participant: String, avatar: Option<Value> },
    /// A Chief was created, edited (a picture too) or deleted
    /// (`chief-events-v1`, cx-ebm.60.4): its id and `created`, `updated` or
    /// `deleted`; a client reads the record with `chief.profile.get`. Not
    /// conversation state; `subscribe` delivers it only to a connection that
    /// echoed the capability in `set-client-info` (never the remote relay or
    /// `conversation.events`).
    Chief { chief: String, change: &'static str },
    /// One of a participant's Send Later messages changed
    /// (`conversation-scheduled-v1`): `scheduled` is the waiting or failed
    /// message, or `removed` its id with `reason` `sent` (and the `seq` it
    /// got) or `cancelled`. Not conversation state (no rev); `subscribe`
    /// delivers it only to connections whose principal is `participant`
    /// (never the remote relay or `conversation.events`).
    Scheduled {
        conversation: String,
        participant: String,
        scheduled: Option<Value>,
        removed: Option<(String, &'static str, Option<u64>)>,
    },
}

impl ConversationEvent {
    /// The subscribe-stream JSON of this event.
    pub fn wire_json(&self) -> Value {
        match self {
            Self::Changed { conversation, rev, transaction, change } => json!({
                "event": "conversation-changed",
                "conversation": conversation,
                "rev": rev,
                "transaction": transaction.as_deref(),
                "change": change,
            }),
            Self::Typing { conversation, participant, on } => json!({
                "event": "conversation-typing",
                "conversation": conversation,
                "participant": participant,
                "on": on,
            }),
            Self::Draft { item, .. } => item.clone(),
            Self::Inbox { conversation, participant, pinned, pin_position, marked_unread } => {
                let mut value = json!({
                    "event": "conversation-inbox-changed",
                    "conversation": conversation,
                    "participant": participant,
                    "pinned": pinned,
                    "marked_unread": marked_unread,
                });
                if let Some(position) = pin_position {
                    value.set("pin_position", json!(position));
                }
                value
            }
            Self::Run { conversation, run, steps } => json!({
                "event": "conversation-run-changed",
                "conversation": conversation,
                "run": run,
                "steps": steps,
            }),
            Self::Live { conversation, frame } => json!({
                "event": "conversation-live",
                "conversation": conversation,
                "frame": frame,
            }),
            Self::Avatar { participant, avatar } => json!({
                "event": "participant-avatar-changed",
                "participant": participant,
                "avatar": avatar,
            }),
            Self::Chief { chief, change } => json!({
                "event": "chief-changed",
                "chief": chief,
                "change": change,
            }),
            Self::Scheduled { conversation, participant, scheduled, removed } => {
                let mut value = json!({
                    "event": "conversation-scheduled-changed",
                    "conversation": conversation,
                    "participant": participant,
                });
                if let Some(map) = value.as_object_mut() {
                    if let Some(scheduled) = scheduled {
                        map.insert("scheduled".to_string(), scheduled.clone());
                    }
                    if let Some((id, reason, seq)) = removed {
                        map.insert(
                            "removed".to_string(),
                            json!({"id": id, "reason": reason, "seq": seq}),
                        );
                    }
                }
                value
            }
        }
    }

    /// The `event` name of the line `subscribe` sends for it, read without building it: a
    /// page relay's mailbox takes only the events its page hears
    /// (server/cmd_subscribe.rs `subscribed_event_name`).
    pub const fn wire_name(&self) -> &'static str {
        match self {
            Self::Changed { .. } => "conversation-changed",
            Self::Typing { .. } => "conversation-typing",
            // `subscribe` sends a draft as its own `conversation-draft` line
            // (server/cmd_subscribe.rs), not as the stored item.
            Self::Draft { .. } => "conversation-draft",
            Self::Inbox { .. } => "conversation-inbox-changed",
            Self::Run { .. } => "conversation-run-changed",
            Self::Live { .. } => "conversation-live",
            Self::Avatar { .. } => "participant-avatar-changed",
            Self::Chief { .. } => "chief-changed",
            Self::Scheduled { .. } => "conversation-scheduled-changed",
        }
    }

    /// Run events go on `subscribe` only to a connection that asked for them.
    pub const fn is_run(&self) -> bool {
        matches!(self, Self::Run { .. })
    }

    /// Live frames go on `subscribe` only to a connection that asked for them.
    pub const fn is_live(&self) -> bool {
        matches!(self, Self::Live { .. })
    }

    /// Avatar changes go on `subscribe` only to a connection that asked.
    pub const fn is_avatar(&self) -> bool {
        matches!(self, Self::Avatar { .. })
    }

    /// Chief changes go on `subscribe` only to a connection that asked.
    pub const fn is_chief(&self) -> bool {
        matches!(self, Self::Chief { .. })
    }

    /// Drafts travel on `conversation.events`, and on `subscribe` only to a
    /// connection that asked for them (`conversation-draft-events-v1`).
    pub const fn is_draft(&self) -> bool {
        matches!(self, Self::Draft { .. })
    }
}

/// Who types where: conversation, then participant, then the connections
/// (control client ids) whose `on` holds it.
pub type TypingByConversation = std::collections::BTreeMap<
    String,
    std::collections::BTreeMap<String, std::collections::BTreeSet<u64>>,
>;

/// The owner's hosting state on the mux: the store, opened on first use, and
/// the lock held across one write and the event it publishes, so subscribers
/// see each conversation's `rev` in commit order. Lock order: `publish`, then
/// `store`, then the workspace registry.
#[derive(Default)]
pub struct ConversationHost {
    pub store: Mutex<Option<ConversationStore>>,
    /// `conversation.draft` replay and rate state (memory only).
    pub drafts: Mutex<crate::conversation_drafts::DraftGate>,
    /// The live text of running runs (`chief-live-v1`, memory only).
    pub live: Mutex<crate::conversation_live::LiveBuffers>,
    pub publish: Mutex<()>,
    /// `conversation-inbox-op`'s recent `op_id`s (memory only). Lock order: this, then
    /// `publish`.
    pub inbox_ops: Mutex<crate::conversation_inbox_once::InboxOpsOnce>,
    /// The participant each connection bound with an agent token (memory only).
    pub bindings: Mutex<std::collections::BTreeMap<u64, String>>,
    /// Who is typing in each conversation now (memory only): typing is never
    /// stored, but a snapshot says who types so a client that missed a
    /// typing item can recover the state. Each typist keeps the connections
    /// that turned it on: it ends when the last of them closes (cmux#32727).
    pub typing: Mutex<TypingByConversation>,
    /// `home-inbox` `since`: each caller's revisioned Home row changes, by
    /// principal (memory only; a new daemon run starts new revisions).
    pub home_changes: Mutex<std::collections::HashMap<String, cmux_conversation::HomeChangeLog>>,
    /// Remote-relay peers, pairing records and revocation limits.
    pub remote: crate::remote_relay_state::RemoteRelayState,
    /// Wakes the Send Later sender when the queue changes.
    pub scheduled: Arc<scheduled::SenderWake>,
}
