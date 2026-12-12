//! The conversation owner's pure reducer (plans/cmux-next/home.md sections 1
//! and 2, capability `local-conversations-v1`).
//!
//! This crate holds the wire types and the validation of every conversation
//! op. It has no I/O, no clock and no randomness: the host passes `now`, new
//! ids and the stored rows an op needs, and persists what [`apply`] returns.
//! The local owner (the cmux daemon) and the cloud owner (`ConversationDO`)
//! run the same reducer, so both speak the same ops and events.

pub mod agent_sender;
mod attachments;
mod budget;
mod card;
mod home;
mod home_delta;
mod home_window;
mod id;
mod link;
mod link_preview;
mod question;
pub mod question_reply;
mod reducer;
mod search;
mod types;
mod widget;

pub use attachments::{
    AttachmentClass, AttachmentReject, DerivedVariant, GENERIC_FILE_TYPE,
    MAX_ATTACHMENT_NAME_CHARS, MAX_DIMENSION, MAX_DURATION_MS, MAX_POSTER_BYTES,
    MAX_PREVIEW_IMAGE_BYTES, attachment_class, is_derived_image_type, is_sha256,
    valid_attachment_name, valid_attachment_part, validate_attachment_meta, validate_derived,
};
pub use budget::{
    BUDGET_WINDOW, MAX_AGENT_TURNS, MIN_AGENT_GAP_MS, check_agent_budget, check_agent_streak,
    in_thread, parse_rfc3339_millis, streak_of, thread_agent_streak, with_turn,
};
pub use card::{
    Card, CardImage, CardSurface, MAX_CARD_CHOICE_CHARS, MAX_CARD_CHOICES, MAX_CARD_IMAGE_BYTES,
    MAX_CARD_IMAGE_DIMENSION, MAX_CARD_SITE_CHARS, MAX_CARD_STEP_CHARS, valid_card,
    valid_card_site, valid_card_target,
};
/// A message's Markdown as its preview words ([`preview_of`]), shared with the apps' Swift `MessagePreview`.
pub use cmux_message_preview::{MessagePreview, Words as PreviewWords};
pub use home::{
    CHIEF_NAME, ChiefState, CloudInboxEntry, HomeInboxInput, HomeKind, HomeListState, HomeRow,
    OWNER_CLOUD, PREVIEW_CHARS, cloud_row, home_inbox, is_markdown, merge_rows, preview_of,
};
pub use home_delta::{HOME_CHANGE_LOG_CAPACITY, HomeChangeLog, HomeDelta};
pub use home_window::{
    HomeHead, HomeOrder, HomeScope, HomeWindow, home_inbox_window, order_digest, owner_and_agents,
};
pub use id::{encode_id, format_rfc3339_millis};
pub use link::{ConversationLink, MAX_LINK_BYTES, format_link, parse_link};
pub use link_preview::{
    MAX_LINK_SITE_CHARS, MAX_LINK_TITLE_CHARS, MAX_LINK_URL_BYTES, valid_link_preview_part,
    valid_link_url,
};
pub use question::{
    MAX_QUESTION_ITEMS, MAX_QUESTION_LABEL_BYTES, MAX_QUESTION_OPTIONS, MAX_QUESTION_PREVIEW_BYTES,
    MAX_QUESTION_TEXT_BYTES, PreviewFormat, Question, QuestionAnswer, QuestionHarness,
    QuestionItem, QuestionOption, QuestionPreview, QuestionSelection, QuestionState, Respondent,
};
pub use reducer::{
    Commit, CreateRequest, OpRequest, Reject, apply, check_typing, create, summary,
    valid_participant_id, valid_token, validate_parts,
};
pub use search::{
    MAX_QUERY_CHARS, MAX_SEARCH_LIMIT, MIN_SEARCH_LIMIT, SNIPPET_CHARS, SearchHit, SearchInput,
    SearchReject, SearchSource, fold_query, message_text, search_conversations, search_hit,
    snippet_of, sort_hits, validate_search,
};
pub use types::{
    AgentClass, Change, ConversationHead, DerivedImage, Message, Op, Origin, Part, PartRef,
    Participant, ParticipantKind, Reaction, ReactionKind, Summary, Tapback, TextRun,
    ThreadResolution, ThreadState, ThreadStatus, WorkStatus,
};
pub use widget::{
    BUILT_IN_WIDGET_PUBLISHERS, MAX_WIDGET_FALLBACK_CHARS, MAX_WIDGET_NAME_BYTES,
    MAX_WIDGET_PROPS_BYTES, Widget, is_extension_widget_app, valid_widget, valid_widget_app,
};

/// `Summary.owner` for conversations owned by a local daemon.
pub const OWNER_LOCAL: &str = "local";
/// Most parts in one message.
pub const MAX_PARTS: usize = 16;
/// Most message ids one reply answers (`answers`).
pub const MAX_ANSWERS: usize = 64;
/// Most UTF-8 bytes of text across a message's text parts.
pub const MAX_TEXT_BYTES: usize = 64 * 1024;
/// Longest title, in characters.
pub const MAX_TITLE_CHARS: usize = 200;
/// Most participants in one conversation.
pub const MAX_PARTICIPANTS: usize = 64;
/// Longest participant display name, in characters.
pub const MAX_DISPLAY_NAME_CHARS: usize = 100;
/// Most text runs in one text part.
pub const MAX_TEXT_RUNS: usize = 1024;
/// Longest work-part preview, in UTF-8 bytes.
pub const MAX_PREVIEW_BYTES: usize = 4096;
/// Longest emoji reaction, in UTF-8 bytes.
pub const MAX_EMOJI_BYTES: usize = 64;

// The wire-shape contracts (fixed JSON the cloud reducer reads too).
#[cfg(test)]
mod question_tests;
#[cfg(test)]
mod tests;
