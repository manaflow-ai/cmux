//! Wire types (plans/cmux-next/home.md section 2). Every field is
//! snake_case; optional fields are omitted when absent.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ParticipantKind {
    Human,
    Agent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentClass {
    Mux,
    Agent,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Participant {
    /// `user_local`, `user_<id>` or `agent_<name>`.
    pub id: String,
    pub kind: ParticipantKind,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_class: Option<AgentClass>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_session: Option<String>,
    /// The person a `remote_<install>` device participant belongs to
    /// (`user_local`): a paired device is the same human as the server's own
    /// user (server-remote-conversations.md section 5, decisions D-B, D-C).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub person: Option<String>,
}

/// Where a message came from. Absent for local messages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Origin {
    /// Sent by a paired install through the remote relay.
    Remote { install: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PartRef {
    pub message_id: String,
    pub part_index: u32,
}

/// A styled range of a text part, in UTF-16 code units.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TextRun {
    pub start: u32,
    pub length: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mention: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkStatus {
    Running,
    Done,
    Failed,
    Waiting,
}

/// A derived image of an attachment (a video's poster, an image's preview):
/// JPEG or WebP bytes stored by their SHA-256 next to the attachment.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DerivedImage {
    pub hash: String,
    pub mime_type: String,
    pub byte_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Part {
    Text {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        runs: Option<Vec<TextRun>>,
    },
    Work {
        session: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        host: Option<String>,
        status: WorkStatus,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview: Option<String>,
    },
    /// A file stored by content hash (attachments.rs). The owner commits it
    /// only when this conversation holds a record of the hash with the same
    /// type and size (and the same poster or preview).
    Attachment {
        /// SHA-256 of the bytes, 64 lowercase hex characters.
        hash: String,
        name: String,
        mime_type: String,
        byte_count: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        width: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        height: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        duration_ms: Option<u64>,
        /// Video only.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        poster: Option<DerivedImage>,
        /// Image only.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview: Option<DerivedImage>,
    },
    /// A link with the preview its sender fetched (link_preview.rs).
    /// Receivers render only from this part and never fetch the URL.
    /// `image` names an ordinary attachment record (JPEG or WebP, at most
    /// `MAX_PREVIEW_IMAGE_BYTES`) the sender uploaded to this conversation;
    /// the owner checks it like an `attachment` part's hash.
    LinkPreview {
        url: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        site: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        image: Option<DerivedImage>,
    },
    /// A question an agent asks a person (question.rs). Only agents post
    /// it; only `question.answer` moves it out of pending, except the
    /// author's edit that cancels it.
    Question(crate::question::Question),
    /// A card an agent shows beside its words (card.rs): a live browser or
    /// computer, a Secure Store sign-in, or suggested next steps. A browser
    /// card's `image` names an attachment record the owner checks.
    Card(crate::card::Card),
    /// An extension's widget (widget.rs): drawn by a client with that
    /// extension, else shown as its fallback text. Only agents post it, and
    /// never one naming a first-party app (cmux ships no widgets of its own).
    Widget(crate::widget::Widget),
    /// A part this build cannot read: a type it does not know (a newer
    /// writer's), or a known type whose fields do not decode. Kept as its
    /// JSON so a reader can skip or show it instead of failing the whole
    /// message; serialized back unchanged. The owner never commits one
    /// (`invalid_parts`). Untagged, so it is tried only after every tagged
    /// variant failed; it must stay the last variant.
    #[serde(untagged)]
    Unknown(serde_json::Value),
}

impl Part {
    /// Whether a message with this part is a counted turn for the loop guard
    /// (budget.rs): text, a question (an agent asking is a turn) or a link
    /// preview (a link-only message is a reply). Work cards and attachments
    /// neither count nor reset the count.
    pub fn counts_as_turn(&self) -> bool {
        matches!(self, Self::Text { .. } | Self::Question(_) | Self::LinkPreview { .. })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tapback {
    Love,
    Like,
    Dislike,
    Laugh,
    Emphasize,
    Question,
}

/// `{"tapback": "love"}` or `{"emoji": "🎉"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReactionKind {
    Tapback(Tapback),
    Emoji(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Reaction {
    pub author: String,
    pub part_index: u32,
    pub kind: ReactionKind,
    pub at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub conversation: String,
    /// 1-based and dense per conversation.
    pub seq: u64,
    pub client_msg_id: String,
    pub author: String,
    pub parts: Vec<Part>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<PartRef>,
    /// The messages this one answers ([`Op::MessageSend`]).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
    /// The ids in `answers` whose work still runs.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers_pending: Vec<String>,
    /// The top root of the thread tree this message is a reply in. A root
    /// has none. Threads nest without a limit: `reply_to` names the parent
    /// (the root or any reply of the same thread), so a reply of a reply
    /// keeps the same `thread_root`. Messages before threads have none
    /// (their `reply_to` stays as it was).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_root: Option<String>,
    /// The thread object a root carries (`thread.update`,
    /// conversation-thread-objects-v1): title, owner and resolution. Only a
    /// root (no `thread_root`) has one; absent when all are empty.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread: Option<ThreadState>,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edited_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retracted_at: Option<String>,
    #[serde(default)]
    pub reactions: Vec<Reaction>,
    /// Set by the owner for a message a paired install sent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
}

/// The thread object of a root message (conversation-thread-objects-v1).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadState {
    /// The thread's title. Absent: readers show the root's first line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// The participant who owns the thread (a person or a Chief).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    /// Set by `status: resolved`. The thread reads as resolved only while no
    /// live reply has a seq above `resolved.seq`: a new reply reopens it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved: Option<ThreadResolution>,
}

impl ThreadState {
    pub fn is_empty(&self) -> bool {
        self.title.is_none() && self.owner.is_none() && self.resolved.is_none()
    }

    /// The status readers show, given the seq of the thread's newest live
    /// reply.
    pub fn status(&self, last_reply_seq: Option<u64>) -> ThreadStatus {
        match &self.resolved {
            Some(resolved) if last_reply_seq.is_none_or(|seq| seq <= resolved.seq) => {
                ThreadStatus::Resolved
            }
            _ => ThreadStatus::Open,
        }
    }
}

/// Who resolved a thread, when, and the conversation's last seq then.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadResolution {
    pub by: String,
    pub at: String,
    pub seq: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThreadStatus {
    Open,
    Resolved,
}

/// The conversation state every op validates against: everything in a
/// [`Summary`] except the owner kind and the last message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConversationHead {
    pub id: String,
    pub title: String,
    pub participants: Vec<Participant>,
    pub last_seq: u64,
    /// Increases by exactly one per committed op.
    pub rev: u64,
    pub created_at: String,
    pub updated_at: String,
    pub read_cursors: BTreeMap<String, u64>,
    /// Agent text messages at the top level since its last human text
    /// message: the loop guard (budget.rs). Always on the wire, as the cloud
    /// head has it.
    #[serde(default)]
    pub agent_text_streak: u32,
    /// When the last agent text message was sent (RFC 3339 UTC, milliseconds).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_agent_text_at: Option<String>,
    /// The same streak per thread (key: the root message id; the top level is
    /// `agent_text_streak`): only threads above 0, absent when none is
    /// (budget.rs, home-core `thread_agent_streaks`).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub thread_agent_streaks: BTreeMap<String, u32>,
}

impl ConversationHead {
    pub fn participant(&self, id: &str) -> Option<&Participant> {
        self.participants.iter().find(|participant| participant.id == id)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Summary {
    pub id: String,
    pub owner: String,
    pub title: String,
    pub participants: Vec<Participant>,
    pub last_seq: u64,
    pub rev: u64,
    pub created_at: String,
    pub updated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message: Option<Message>,
    pub read_cursors: BTreeMap<String, u64>,
}

/// One conversation op, tagged by `kind`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum Op {
    #[serde(rename = "message.send")]
    MessageSend {
        client_msg_id: String,
        parts: Vec<Part>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reply_to: Option<PartRef>,
        /// The ids of the messages this reply answers (an agent's turn
        /// reply). Old readers ignore it; empty is left off the wire.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        answers: Vec<String>,
        /// The ids in `answers` whose work (subagents) still runs: more
        /// replies to them follow.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        answers_pending: Vec<String>,
        /// The thread root this message replies in: a message of this
        /// conversation that is not itself in a thread. With `reply_to`, it
        /// must be the parent or the parent's own root; without it, a
        /// `reply_to` parent in a thread gives its root (nested threads).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thread_root: Option<String>,
    },
    #[serde(rename = "message.edit")]
    MessageEdit { message_id: String, parts: Vec<Part> },
    #[serde(rename = "message.retract")]
    MessageRetract { message_id: String },
    #[serde(rename = "reaction.add")]
    ReactionAdd { message_id: String, part_index: u32, reaction: ReactionKind },
    #[serde(rename = "reaction.remove")]
    ReactionRemove { message_id: String, part_index: u32, reaction: ReactionKind },
    #[serde(rename = "read_cursor.set")]
    ReadCursorSet { seq: u64 },
    #[serde(rename = "participants.add")]
    ParticipantsAdd { participant: Participant },
    #[serde(rename = "title.set")]
    TitleSet { title: String },
    /// A person answers the question part at `part_index`.
    #[serde(rename = "question.answer")]
    QuestionAnswer { message_id: String, part_index: u32, answer: crate::question::QuestionAnswer },
    /// Sets the thread object of root `root` (conversation-thread-objects-v1):
    /// any participant, a Chief too. An empty `title` or `owner` clears it;
    /// `status` resolves or reopens the thread.
    #[serde(rename = "thread.update")]
    ThreadUpdate {
        root: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<ThreadStatus>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        owner: Option<String>,
    },
}

impl Op {
    /// The existing message this op changes, which the host loads.
    pub fn target_message_id(&self) -> Option<&str> {
        match self {
            Self::MessageEdit { message_id, .. }
            | Self::MessageRetract { message_id }
            | Self::ReactionAdd { message_id, .. }
            | Self::ReactionRemove { message_id, .. }
            | Self::QuestionAnswer { message_id, .. } => Some(message_id),
            Self::ThreadUpdate { root, .. } => Some(root),
            Self::MessageSend { .. }
            | Self::ReadCursorSet { .. }
            | Self::ParticipantsAdd { .. }
            | Self::TitleSet { .. } => None,
        }
    }

    /// The message a `message.send` replies to, which the host loads.
    pub fn reply_to(&self) -> Option<&PartRef> {
        match self {
            Self::MessageSend { reply_to, .. } => reply_to.as_ref(),
            _ => None,
        }
    }

    /// The thread root a `message.send` replies in, which the host loads.
    pub fn thread_root(&self) -> Option<&str> {
        match self {
            Self::MessageSend { thread_root, .. } => thread_root.as_deref(),
            _ => None,
        }
    }

    /// True for `message.send`, which needs a new message id.
    pub fn is_send(&self) -> bool {
        matches!(self, Self::MessageSend { .. })
    }
}

/// What a committed op changed, carried by `conversation-changed`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum Change {
    /// A new message.
    Message {
        message: Message,
    },
    /// An edited or retracted message, or one whose reactions changed.
    MessageUpdated {
        message: Message,
    },
    ReadCursor {
        participant: String,
        seq: u64,
    },
    /// Conversation metadata (title, participants) changed, or it was created.
    Conversation {
        conversation: Box<Summary>,
    },
}
