//! Validation and state transitions for conversation ops (the rule table in
//! plans/cmux-next/home.md section 2).

use crate::types::{
    Change, ConversationHead, Message, Op, Part, Participant, ParticipantKind, Reaction,
    ReactionKind, Summary, ThreadResolution, ThreadStatus,
};
use crate::{
    MAX_DISPLAY_NAME_CHARS, MAX_EMOJI_BYTES, MAX_PARTICIPANTS, MAX_PARTS, MAX_PREVIEW_BYTES,
    MAX_TEXT_BYTES, MAX_TEXT_RUNS, MAX_TITLE_CHARS, OWNER_LOCAL,
};

/// Why the owner refused an op. [`Reject::code`] is the stable wire reason.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reject {
    /// The actor is not a participant of the conversation.
    NotParticipant,
    /// Only the author may edit or retract a message.
    NotAuthor,
    /// The target or reply-to message does not exist in this conversation.
    UnknownMessage,
    /// Parts are empty, too many, too long, or malformed, or the
    /// `answers` lists are.
    InvalidParts,
    /// The idempotency key was used before with a different request.
    IdempotencyConflict,
    /// A read cursor may not move backwards.
    CursorRegression,
    /// The conversation does not exist.
    UnknownConversation,
    /// A read cursor may not pass the last message.
    CursorOutOfRange,
    /// The message was retracted and can no longer change.
    Retracted,
    /// `client_msg_id` is malformed or differs from the idempotency key.
    InvalidClientMsgId,
    /// The part index names no part of the message.
    InvalidPartIndex,
    /// The actor already has this reaction on this part.
    DuplicateReaction,
    /// The actor has no such reaction on this part.
    UnknownReaction,
    /// The reaction kind is malformed (for example an empty emoji).
    InvalidReaction,
    /// A participant with this id already exists.
    DuplicateParticipant,
    /// A participant record is malformed, or the conversation is full.
    InvalidParticipant,
    /// A title must have 1 to 200 characters.
    InvalidTitle,
    /// Agents already posted the most messages allowed since the last human
    /// message (budget.rs).
    AgentBudget,
    /// An agent posted less than the minimum gap after the last agent message.
    AgentRate,
    /// The request names an actor other than the connection's principal.
    ActorMismatch,
    /// An attachment part names a hash this conversation holds no record of
    /// (never uploaded here, or swept before the send arrived). The host checks it.
    UnknownAttachment,
    /// An attachment part's type, size, poster or preview differs from the
    /// conversation's record of its hash. The host checks it.
    AttachmentMismatch,
    /// Only a human answers a question; an agent never does.
    HumanOnly,
    /// The question was already answered or cancelled.
    QuestionClosed,
    /// The answer misses an item, names an unknown option, chooses too many,
    /// or types Other where the item does not allow it.
    InvalidAnswer,
    /// `thread_root` names no message of this conversation, a message that
    /// is itself in a thread (`thread_root` is always the top root), or a
    /// root that is not the `reply_to` parent's own root.
    InvalidThreadRoot,
    /// A `thread.update` sets none of `title`, `status` and `owner`.
    InvalidThreadUpdate,
    /// A `thread.update` `owner` is not a participant of the conversation.
    InvalidThreadOwner,
}

impl Reject {
    pub const ALL: [Self; 28] = [
        Self::NotParticipant,
        Self::NotAuthor,
        Self::UnknownMessage,
        Self::InvalidParts,
        Self::IdempotencyConflict,
        Self::CursorRegression,
        Self::UnknownConversation,
        Self::CursorOutOfRange,
        Self::Retracted,
        Self::InvalidClientMsgId,
        Self::InvalidPartIndex,
        Self::DuplicateReaction,
        Self::UnknownReaction,
        Self::InvalidReaction,
        Self::DuplicateParticipant,
        Self::InvalidParticipant,
        Self::InvalidTitle,
        Self::AgentBudget,
        Self::AgentRate,
        Self::ActorMismatch,
        Self::UnknownAttachment,
        Self::AttachmentMismatch,
        Self::HumanOnly,
        Self::QuestionClosed,
        Self::InvalidAnswer,
        Self::InvalidThreadRoot,
        Self::InvalidThreadUpdate,
        Self::InvalidThreadOwner,
    ];

    pub fn code(self) -> &'static str {
        match self {
            Self::NotParticipant => "not_participant",
            Self::NotAuthor => "not_author",
            Self::UnknownMessage => "unknown_message",
            Self::InvalidParts => "invalid_parts",
            Self::IdempotencyConflict => "idempotency_conflict",
            Self::CursorRegression => "cursor_regression",
            Self::UnknownConversation => "unknown_conversation",
            Self::CursorOutOfRange => "cursor_out_of_range",
            Self::Retracted => "retracted",
            Self::InvalidClientMsgId => "invalid_client_msg_id",
            Self::InvalidPartIndex => "invalid_part_index",
            Self::DuplicateReaction => "duplicate_reaction",
            Self::UnknownReaction => "unknown_reaction",
            Self::InvalidReaction => "invalid_reaction",
            Self::DuplicateParticipant => "duplicate_participant",
            Self::InvalidParticipant => "invalid_participant",
            Self::InvalidTitle => "invalid_title",
            Self::AgentBudget => "agent_budget",
            Self::AgentRate => "agent_rate",
            Self::ActorMismatch => "actor_mismatch",
            Self::UnknownAttachment => "unknown_attachment",
            Self::AttachmentMismatch => "attachment_mismatch",
            Self::HumanOnly => "human_only",
            Self::QuestionClosed => "question_closed",
            Self::InvalidAnswer => "invalid_answer",
            Self::InvalidThreadRoot => "invalid_thread_root",
            Self::InvalidThreadUpdate => "invalid_thread_update",
            Self::InvalidThreadOwner => "invalid_thread_owner",
        }
    }
}

impl std::fmt::Display for Reject {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.code())
    }
}

impl std::error::Error for Reject {}

/// The result of one committed op: the new head, the message row to upsert
/// (for message ops) and the change to publish after the commit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Commit {
    pub head: ConversationHead,
    pub message: Option<Message>,
    pub change: Change,
}

/// One op and the stored rows it needs. The host loads `target` for ops that
/// name a message ([`Op::target_message_id`]), `reply_target` for a send with
/// `reply_to` ([`Op::reply_to`]), `thread_target` for a send with
/// `thread_root` ([`Op::thread_root`]), and the conversation's last message.
#[derive(Debug, Clone, Copy)]
pub struct OpRequest<'a> {
    pub actor: &'a str,
    pub idempotency_key: &'a str,
    pub op: &'a Op,
    /// RFC 3339 UTC with milliseconds.
    pub now: &'a str,
    /// The id a `message.send` assigns to its message.
    pub new_message_id: &'a str,
    pub target: Option<&'a Message>,
    pub reply_target: Option<&'a Message>,
    pub thread_target: Option<&'a Message>,
    pub last_message: Option<&'a Message>,
}

/// A new conversation.
#[derive(Debug, Clone, Copy)]
pub struct CreateRequest<'a> {
    /// The owner-assigned conversation id.
    pub id: &'a str,
    pub actor: &'a str,
    pub title: &'a str,
    pub participants: &'a [Participant],
    pub now: &'a str,
}

/// Validate a new conversation and return its head at `rev` 1.
pub fn create(request: &CreateRequest<'_>) -> Result<ConversationHead, Reject> {
    validate_title(request.title)?;
    if request.participants.is_empty() || request.participants.len() > MAX_PARTICIPANTS {
        return Err(Reject::InvalidParticipant);
    }
    for (index, participant) in request.participants.iter().enumerate() {
        validate_participant(participant)?;
        if request.participants[..index].iter().any(|earlier| earlier.id == participant.id) {
            return Err(Reject::DuplicateParticipant);
        }
    }
    if !request.participants.iter().any(|participant| participant.id == request.actor) {
        return Err(Reject::NotParticipant);
    }
    Ok(ConversationHead {
        id: request.id.to_string(),
        title: request.title.to_string(),
        participants: request.participants.to_vec(),
        last_seq: 0,
        rev: 1,
        created_at: request.now.to_string(),
        updated_at: request.now.to_string(),
        read_cursors: Default::default(),
        agent_text_streak: 0,
        last_agent_text_at: None,
        thread_agent_streaks: Default::default(),
    })
}

/// A typing indicator is accepted only from a participant.
pub fn check_typing(head: &ConversationHead, actor: &str) -> Result<(), Reject> {
    require_participant(head, actor)
}

/// The wire summary of a conversation.
pub fn summary(head: &ConversationHead, last_message: Option<&Message>) -> Summary {
    Summary {
        id: head.id.clone(),
        owner: OWNER_LOCAL.to_string(),
        title: head.title.clone(),
        participants: head.participants.clone(),
        last_seq: head.last_seq,
        rev: head.rev,
        created_at: head.created_at.clone(),
        updated_at: head.updated_at.clone(),
        last_message: last_message.cloned(),
        read_cursors: head.read_cursors.clone(),
    }
}

/// Validate one op against the head and return what to commit. Every
/// committed op increases `rev` by exactly one.
pub fn apply(head: &ConversationHead, request: &OpRequest<'_>) -> Result<Commit, Reject> {
    require_participant(head, request.actor)?;
    let mut next = head.clone();
    next.rev = head.rev + 1;
    let now = request.now;
    let (message, change) = match request.op {
        Op::MessageSend {
            client_msg_id,
            parts,
            reply_to,
            answers,
            answers_pending,
            thread_root,
        } => {
            if client_msg_id != request.idempotency_key || !valid_token(client_msg_id) {
                return Err(Reject::InvalidClientMsgId);
            }
            validate_parts(parts)?;
            validate_answers(answers, answers_pending)?;
            let is_agent =
                head.participant(request.actor).is_some_and(|p| p.kind == ParticipantKind::Agent);
            let bad_question = |part: &Part| match part {
                Part::Question(question) => {
                    !is_agent || question.state != crate::question::QuestionState::Pending
                }
                // Only an agent shows cards (card.rs).
                Part::Card(_) => !is_agent,
                Part::Widget(_) => !is_agent,
                _ => false,
            };
            if parts.iter().any(bad_question) {
                return Err(Reject::InvalidParts);
            }
            let mut parent = None;
            if let Some(reply_to) = reply_to {
                let replied = request
                    .reply_target
                    .filter(|message| {
                        message.id == reply_to.message_id && message.conversation == head.id
                    })
                    .ok_or(Reject::UnknownMessage)?;
                if reply_to.part_index as usize >= replied.parts.len() {
                    return Err(Reject::InvalidPartIndex);
                }
                parent = Some(replied);
            }
            if let Some(thread_root) = thread_root {
                request
                    .thread_target
                    .filter(|root| {
                        root.id == *thread_root
                            && root.conversation == head.id
                            && root.thread_root.is_none()
                    })
                    .ok_or(Reject::InvalidThreadRoot)?;
            }
            // Threads nest without a limit (conversation-tree-v1): `reply_to`
            // is the parent, `thread_root` the top root of the whole tree. A
            // parent in a thread passes its root on, so a reply to any reply
            // stays in that thread; a named root must be the parent's own.
            let thread_root = match (thread_root.as_ref(), parent) {
                (Some(root), Some(parent)) => {
                    if parent.id != *root && parent.thread_root.as_deref() != Some(root.as_str()) {
                        return Err(Reject::InvalidThreadRoot);
                    }
                    Some(root.clone())
                }
                (Some(root), None) => Some(root.clone()),
                (None, Some(parent)) => parent.thread_root.clone(),
                (None, None) => None,
            };
            next.last_seq = head.last_seq + 1;
            next.updated_at = now.to_string();
            // The loop guard counts text only; a work card neither counts nor resets it.
            // It counts in the thread the message joins (budget.rs).
            if parts.iter().any(Part::counts_as_turn) {
                let author = head.participant(request.actor);
                let agent = author.is_some_and(|p| p.kind == ParticipantKind::Agent);
                crate::budget::with_turn(&mut next, thread_root.as_deref(), agent, now, None);
            }
            let message = Message {
                id: request.new_message_id.to_string(),
                conversation: head.id.clone(),
                seq: next.last_seq,
                client_msg_id: client_msg_id.clone(),
                author: request.actor.to_string(),
                parts: parts.clone(),
                reply_to: reply_to.clone(),
                answers: answers.clone(),
                answers_pending: answers_pending.clone(),
                thread_root,
                thread: None,
                created_at: now.to_string(),
                edited_at: None,
                retracted_at: None,
                reactions: Vec::new(),
                origin: None,
            };
            // A sender that had read everything before its send has read its
            // own message too, for every client of this owner. One that had
            // not keeps its cursor, so a message it never read (an agent's
            // unhandled turn) stays unread. The change stays `message`;
            // clients read the cursor from the head (corpus notes, cx-59n8.4).
            if head.read_cursors.get(request.actor).copied().unwrap_or(0) >= head.last_seq {
                next.read_cursors.insert(request.actor.to_string(), next.last_seq);
            }
            let change = Change::Message { message: message.clone() };
            (Some(message), change)
        }
        // Edits, retractions and reactions change a message, not the
        // conversation list order, so `updated_at` stays (their change
        // carries only the message).
        Op::MessageEdit { message_id, parts } => {
            let mut message = target(head, request, message_id)?;
            if message.author != request.actor {
                return Err(Reject::NotAuthor);
            }
            if message.retracted_at.is_some() {
                return Err(Reject::Retracted);
            }
            validate_parts(parts)?;
            crate::question::check_edit(&message.parts, parts)?;
            let is_agent =
                head.participant(request.actor).is_some_and(|p| p.kind == ParticipantKind::Agent);
            if !is_agent && parts.iter().any(|part| matches!(part, Part::Card(_))) {
                return Err(Reject::InvalidParts);
            }
            message.parts = parts.clone();
            message.edited_at = Some(now.to_string());
            let part_count = message.parts.len();
            message.reactions.retain(|reaction| (reaction.part_index as usize) < part_count);
            updated(message)
        }
        Op::MessageRetract { message_id } => {
            let mut message = target(head, request, message_id)?;
            if message.author != request.actor {
                return Err(Reject::NotAuthor);
            }
            if message.retracted_at.is_some() {
                return Err(Reject::Retracted);
            }
            message.parts.clear();
            message.reactions.clear();
            message.retracted_at = Some(now.to_string());
            updated(message)
        }
        Op::ReactionAdd { message_id, part_index, reaction } => {
            let mut message = target(head, request, message_id)?;
            if message.retracted_at.is_some() {
                return Err(Reject::Retracted);
            }
            if *part_index as usize >= message.parts.len() {
                return Err(Reject::InvalidPartIndex);
            }
            validate_reaction(reaction)?;
            if message.reactions.iter().any(|existing| {
                existing.author == request.actor
                    && existing.part_index == *part_index
                    && existing.kind == *reaction
            }) {
                return Err(Reject::DuplicateReaction);
            }
            message.reactions.push(Reaction {
                author: request.actor.to_string(),
                part_index: *part_index,
                kind: reaction.clone(),
                at: now.to_string(),
            });
            updated(message)
        }
        Op::ReactionRemove { message_id, part_index, reaction } => {
            let mut message = target(head, request, message_id)?;
            if message.retracted_at.is_some() {
                return Err(Reject::Retracted);
            }
            let position = message
                .reactions
                .iter()
                .position(|existing| {
                    existing.author == request.actor
                        && existing.part_index == *part_index
                        && existing.kind == *reaction
                })
                .ok_or(Reject::UnknownReaction)?;
            message.reactions.remove(position);
            updated(message)
        }
        Op::ReadCursorSet { seq } => {
            if *seq > head.last_seq {
                return Err(Reject::CursorOutOfRange);
            }
            let current = head.read_cursors.get(request.actor).copied().unwrap_or(0);
            if *seq < current {
                return Err(Reject::CursorRegression);
            }
            // Reading does not reorder the conversation list, so
            // `updated_at` stays.
            next.read_cursors.insert(request.actor.to_string(), *seq);
            (None, Change::ReadCursor { participant: request.actor.to_string(), seq: *seq })
        }
        Op::ParticipantsAdd { participant } => {
            validate_participant(participant)?;
            if head.participant(&participant.id).is_some() {
                return Err(Reject::DuplicateParticipant);
            }
            if head.participants.len() >= MAX_PARTICIPANTS {
                return Err(Reject::InvalidParticipant);
            }
            next.participants.push(participant.clone());
            next.updated_at = now.to_string();
            let conversation = Box::new(summary(&next, request.last_message));
            (None, Change::Conversation { conversation })
        }
        Op::QuestionAnswer { message_id, part_index, answer } => {
            let mut message = target(head, request, message_id)?;
            if message.retracted_at.is_some() {
                return Err(Reject::Retracted);
            }
            let actor = head.participant(request.actor).ok_or(Reject::NotParticipant)?;
            let Some(Part::Question(question)) = message.parts.get_mut(*part_index as usize) else {
                return Err(Reject::InvalidPartIndex);
            };
            crate::question::answer(question, answer, actor, now)?;
            // A person's answer (human only) is a person's turn in the
            // question's thread: agents may go on there.
            let thread_root = message.thread_root.clone();
            crate::budget::with_turn(&mut next, thread_root.as_deref(), false, now, None);
            updated(message)
        }
        // A thread object lives on its root (conversation-thread-objects-v1).
        // Like an edit it changes a message, not the list order, so
        // `updated_at` stays; any participant may set it, a Chief too.
        Op::ThreadUpdate { root, title, status, owner } => {
            let mut message = target(head, request, root)?;
            if message.thread_root.is_some() {
                return Err(Reject::InvalidThreadRoot);
            }
            if title.is_none() && status.is_none() && owner.is_none() {
                return Err(Reject::InvalidThreadUpdate);
            }
            let mut state = message.thread.take().unwrap_or_default();
            if let Some(title) = title {
                // An empty title clears it (readers show the root's first line).
                let count = title.chars().count();
                if count > MAX_TITLE_CHARS || title.chars().any(char::is_control) {
                    return Err(Reject::InvalidTitle);
                }
                state.title = (count > 0).then(|| title.clone());
            }
            if let Some(owner) = owner {
                if !owner.is_empty() && head.participant(owner).is_none() {
                    return Err(Reject::InvalidThreadOwner);
                }
                state.owner = (!owner.is_empty()).then(|| owner.clone());
            }
            match status {
                Some(ThreadStatus::Resolved) => {
                    state.resolved = Some(ThreadResolution {
                        by: request.actor.to_string(),
                        at: now.to_string(),
                        seq: head.last_seq,
                    });
                }
                Some(ThreadStatus::Open) => state.resolved = None,
                None => {}
            }
            message.thread = (!state.is_empty()).then_some(state);
            updated(message)
        }
        Op::TitleSet { title } => {
            validate_title(title)?;
            next.title = title.clone();
            next.updated_at = now.to_string();
            let conversation = Box::new(summary(&next, request.last_message));
            (None, Change::Conversation { conversation })
        }
    };
    Ok(Commit { head: next, message, change })
}

fn updated(message: Message) -> (Option<Message>, Change) {
    let change = Change::MessageUpdated { message: message.clone() };
    (Some(message), change)
}

fn target(
    head: &ConversationHead,
    request: &OpRequest<'_>,
    message_id: &str,
) -> Result<Message, Reject> {
    request
        .target
        .filter(|message| message.id == message_id && message.conversation == head.id)
        .cloned()
        .ok_or(Reject::UnknownMessage)
}

fn require_participant(head: &ConversationHead, actor: &str) -> Result<(), Reject> {
    if head.participant(actor).is_some() { Ok(()) } else { Err(Reject::NotParticipant) }
}

/// An opaque client token (idempotency key, `client_msg_id`): 1 to 128
/// printable ASCII characters.
/// `answers` names at most [`MAX_ANSWERS`] distinct message ids, and
/// `answers_pending` only ids of `answers`. The ids are not looked up: a
/// reply may answer a message the owner already trimmed.
fn validate_answers(answers: &[String], pending: &[String]) -> Result<(), Reject> {
    let distinct = |ids: &[String]| {
        ids.iter().enumerate().all(|(i, id)| valid_token(id) && !ids[..i].contains(id))
    };
    if answers.len() > crate::MAX_ANSWERS
        || !distinct(answers)
        || !distinct(pending)
        || pending.iter().any(|id| !answers.contains(id))
    {
        return Err(Reject::InvalidParts);
    }
    Ok(())
}

pub fn valid_token(token: &str) -> bool {
    !token.is_empty() && token.len() <= 128 && token.bytes().all(|byte| byte.is_ascii_graphic())
}

/// `user_<id>`, `agent_<name>` or `remote_<install>` (a paired device of a
/// person), where the suffix is 1 to 64 characters of ASCII letters, digits,
/// `_`, `.` or `-`.
pub fn valid_participant_id(id: &str) -> bool {
    let suffix = id
        .strip_prefix("user_")
        .or_else(|| id.strip_prefix("agent_"))
        .or_else(|| id.strip_prefix("remote_"));
    suffix.is_some_and(|suffix| {
        !suffix.is_empty()
            && suffix.len() <= 64
            && suffix
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-'))
    })
}

fn validate_title(title: &str) -> Result<(), Reject> {
    let count = title.chars().count();
    if count == 0 || count > MAX_TITLE_CHARS || title.chars().any(char::is_control) {
        return Err(Reject::InvalidTitle);
    }
    Ok(())
}

fn validate_participant(participant: &Participant) -> Result<(), Reject> {
    // A `remote_` device is a human that names its person (a `user_` id);
    // every other participant has no person.
    let person = participant.person.as_deref();
    let prefix_matches = match participant.kind {
        ParticipantKind::Human if participant.id.starts_with("remote_") => {
            participant.agent_class.is_none()
                && person.is_some_and(|person| person.starts_with("user_"))
                && person.is_some_and(valid_participant_id)
        }
        ParticipantKind::Human => {
            participant.id.starts_with("user_")
                && participant.agent_class.is_none()
                && person.is_none()
        }
        ParticipantKind::Agent => participant.id.starts_with("agent_") && person.is_none(),
    };
    let name_chars = participant.display_name.chars().count();
    let valid = valid_participant_id(&participant.id)
        && prefix_matches
        && name_chars > 0
        && name_chars <= MAX_DISPLAY_NAME_CHARS
        && !participant.display_name.chars().any(char::is_control)
        && participant.acp_session.as_deref().is_none_or(|session| {
            !session.is_empty()
                && session.len() <= 256
                && session.bytes().all(|byte| byte.is_ascii_graphic())
        });
    if valid { Ok(()) } else { Err(Reject::InvalidParticipant) }
}

fn validate_reaction(reaction: &ReactionKind) -> Result<(), Reject> {
    match reaction {
        ReactionKind::Tapback(_) => Ok(()),
        ReactionKind::Emoji(emoji) => {
            if emoji.is_empty()
                || emoji.len() > MAX_EMOJI_BYTES
                || emoji
                    .chars()
                    .any(|character| character.is_control() || character.is_whitespace())
            {
                Err(Reject::InvalidReaction)
            } else {
                Ok(())
            }
        }
    }
}

fn valid_short_text(value: &str, max_bytes: usize) -> bool {
    !value.is_empty() && value.len() <= max_bytes && !value.chars().any(char::is_control)
}

/// The shape rules of a part list, as a send or an edit checks them (an
/// import checks the same).
pub fn validate_parts(parts: &[Part]) -> Result<(), Reject> {
    if parts.is_empty() || parts.len() > MAX_PARTS {
        return Err(Reject::InvalidParts);
    }
    let mut text_bytes = 0_usize;
    for part in parts {
        match part {
            Part::Text { text, runs } => {
                if text.is_empty() {
                    return Err(Reject::InvalidParts);
                }
                text_bytes += text.len();
                if text_bytes > MAX_TEXT_BYTES {
                    return Err(Reject::InvalidParts);
                }
                if let Some(runs) = runs {
                    let utf16_len = text.encode_utf16().count() as u64;
                    if runs.len() > MAX_TEXT_RUNS {
                        return Err(Reject::InvalidParts);
                    }
                    for run in runs {
                        let end = u64::from(run.start) + u64::from(run.length);
                        let mention_ok = run.mention.as_deref().is_none_or(valid_participant_id);
                        let link_ok =
                            run.link.as_deref().is_none_or(|link| valid_short_text(link, 2048));
                        if run.length == 0 || end > utf16_len || !mention_ok || !link_ok {
                            return Err(Reject::InvalidParts);
                        }
                    }
                }
            }
            Part::Work { session, host, preview, .. } => {
                let valid = valid_short_text(session, 256)
                    && host.as_deref().is_none_or(|host| valid_short_text(host, 256))
                    && preview.as_deref().is_none_or(|preview| preview.len() <= MAX_PREVIEW_BYTES);
                if !valid {
                    return Err(Reject::InvalidParts);
                }
            }
            Part::Attachment { .. } => {
                if !crate::attachments::valid_attachment_part(part) {
                    return Err(Reject::InvalidParts);
                }
            }
            Part::LinkPreview { .. } => {
                if !crate::link_preview::valid_link_preview_part(part) {
                    return Err(Reject::InvalidParts);
                }
            }
            Part::Question(question) => crate::question::validate(question)?,
            Part::Card(card) => {
                if !crate::card::valid_card(card) {
                    return Err(Reject::InvalidParts);
                }
            }
            Part::Widget(widget) => {
                if !crate::widget::valid_widget(widget) {
                    return Err(Reject::InvalidParts);
                }
            }
            Part::Unknown(_) => return Err(Reject::InvalidParts),
        }
    }
    Ok(())
}
