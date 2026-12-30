//! Pure rules of the brain host: the wake rule (home.md section 5), the
//! supervisor's prompt texts and status mapping, and reply keys. Port of
//! `mux/host/src/wake.ts` and `supervisor.ts`; the texts are the same bytes.

use cmux_conversation::{AgentClass, Message, Part, ParticipantKind, Summary, WorkStatus};

use std::fmt::Write as _;

use crate::acp::{SessionStatus, SessionSummary, js_trim, utf16_prefix_slice};

/// The Mac user's participant id.
pub const USER_LOCAL: &str = "user_local";
/// The Chief's participant id (wire id kept from phase A, decision D3).
pub const AGENT_MUX: &str = "agent_mux";
/// The Chief's acpmux session name.
pub const MUX_SESSION_NAME: &str = "mux";
/// The default conversation's create key: the app's Home Chief conversation
/// (HomeChiefName.createKey), so the user has one Chief conversation. Before:
/// "mux-home-default" (a host.json that names it switches once, at the next
/// daemon connect).
pub const DEFAULT_CONVERSATION_KEY: &str = "home-chief";
/// The Home Chief conversation's title and the Chief participant's name (the
/// app's HomeChiefName).
pub const CHIEF_CONVERSATION_TITLE: &str = "Chief";
pub const CHIEF_DISPLAY_NAME: &str = "Chief";
/// Tag on every agent the Chief started; its value is the Chief's session name.
pub const PARENT_TAG: &str = "mux.parent";
/// acpmux's names for a session in a person's approval card (its
/// `hub/permissions/display.rs`): who asks (`mux.label` on the asker), and
/// whom a message reaches (`mux.handle` and `mux.label` on a child, found
/// among the sessions whose `mux.parent` is the asker's `mux.children`).
pub const LABEL_TAG: &str = "mux.label";
pub const HANDLE_TAG: &str = "mux.handle";
pub const CHILDREN_TAG: &str = "mux.children";
/// Prefix of host prompts about child agents.
pub const EVENT_PREFIX: &str = "[mux-event]";
/// The owner's minimum gap between agent messages (2 s) plus a margin.
pub const AGENT_GAP_RETRY_MS: u64 = 2_200;
/// Extra delay before the one-shot outbox timer fires after the gap.
pub const AGENT_GAP_TIMER_SLACK_MS: u64 = 50;
/// Messages per catch-up page (the owner's maximum).
pub const PAGE: u32 = 500;

const EXCERPT: usize = 600;

/// The participant id prefix of a paired install (the relay's remote participant).
pub const REMOTE_PREFIX: &str = "remote_";

/// Which messages of a group conversation wake a Chief.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum GroupWake {
    /// Only a mention of the Chief or a reply to one of its messages (the
    /// default, home.md section 5).
    #[default]
    Mention,
    /// Every person's message: the Chief reads the whole conversation and
    /// decides itself whether to act (a Chief that acts on its own).
    Every,
}

/// Whether a message wakes the Chief: it participates and either the
/// conversation has one human and one agent, or it is a DM with the Chief,
/// or the message mentions the Chief or replies to one of its messages.
pub fn wakes(summary: &Summary, message: &Message, is_mux_message: impl Fn(&str) -> bool) -> bool {
    let rule = WakeRule { chief: AGENT_MUX, group: GroupWake::Mention, chiefs: false };
    wakes_as(&rule, summary, message, is_mux_message)
}

/// Which messages wake one Chief.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WakeRule<'a> {
    /// The Chief's participant id (one of several Chiefs on one owner).
    pub chief: &'a str,
    /// The group rule.
    pub group: GroupWake,
    /// Whether another Chief's message (an agent with `agent_class` mux)
    /// wakes it as a person's does. The owner's per-thread budget
    /// (`cmux_conversation::MAX_AGENT_TURNS`) bounds Chief-to-Chief talk; the
    /// caller may pre-check it with `cmux_conversation::thread_agent_streak`.
    pub chiefs: bool,
}

/// Whether `id` is a Chief of `summary` (an agent of class mux).
pub fn is_chief(summary: &Summary, id: &str) -> bool {
    summary.participants.iter().any(|p| {
        p.id == id && p.kind == ParticipantKind::Agent && p.agent_class == Some(AgentClass::Mux)
    })
}

/// Whether `message` was written by this Chief owner's own local identity or
/// one of that person's paired devices. Other human participants may wake a
/// Chief, but they cannot authorize effects on the owner's machine.
pub fn is_owner_message(summary: &Summary, message: &Message) -> bool {
    is_owner_message_as(summary, message, USER_LOCAL)
}

/// [`is_owner_message`] for an explicit owner participant id (a placed Cloud
/// brain uses its `user_...` owner rather than the local `user_local`).
/// A message another agent sent through the owner's CLI (its
/// `client_msg_id` names that agent, `cmux_conversation::agent_sender`) is
/// that agent's, never the owner's, whoever posted it.
pub fn is_owner_message_as(summary: &Summary, message: &Message, owner: &str) -> bool {
    agent_sender_as(summary, message, owner).is_none()
        && is_owner_author_as(summary, message, owner)
}

/// The acpmux session that sent `message` through the owner's CLI, when the
/// owner (or one of their devices) posted it and its `client_msg_id` names
/// one. Another author's marker names nobody: a person who forges it gains
/// nothing (their message is not the owner's either way).
pub fn agent_sender_as(
    summary: &Summary,
    message: &Message,
    owner: &str,
) -> Option<cmux_conversation::agent_sender::AgentSender> {
    let sender = cmux_conversation::agent_sender::of_message(message)?;
    is_owner_author_as(summary, message, owner).then_some(sender)
}

/// Whether the owner (or one of their paired devices) posted `message`,
/// whatever it says it carries.
pub fn is_owner_author_as(summary: &Summary, message: &Message, owner: &str) -> bool {
    summary.participants.iter().any(|p| {
        p.id == message.author
            && p.kind == ParticipantKind::Human
            && (p.id == owner || p.person.as_deref() == Some(owner))
    })
}

/// [`wakes`] for the Chief `rule.chief` with the group rule `rule.group`. A
/// Chief never wakes on its own message. Other agents never wake it; other
/// Chiefs do only with `rule.chiefs`.
pub fn wakes_as(
    rule: &WakeRule<'_>,
    summary: &Summary,
    message: &Message,
    is_mux_message: impl Fn(&str) -> bool,
) -> bool {
    let chief = rule.chief;
    let group = rule.group;
    let Some(author) = summary.participants.iter().find(|p| p.id == message.author) else {
        return false;
    };
    if message.author == chief {
        return false;
    }
    let by_chief = rule.chiefs && is_chief(summary, &message.author);
    if author.kind != ParticipantKind::Human && !by_chief {
        return false;
    }
    // The remote-origin gate (server-remote-conversations.md section 6; the
    // TypeScript rules.wakes). Default deny: a device message passes only
    // when the owner stamped it as relayed from exactly this author
    // (`origin.install`, author `remote_<install>`) and the author is the
    // owner's own paired device (a human whose person is user_local).
    let remote = message.origin.is_some()
        || author.person.is_some()
        || message.author.starts_with(REMOTE_PREFIX);
    if remote {
        let Some(cmux_conversation::Origin::Remote { install }) = &message.origin else {
            return false;
        };
        if install.is_empty()
            || message.author.strip_prefix(REMOTE_PREFIX) != Some(install.as_str())
            || author.person.as_deref() != Some(USER_LOCAL)
        {
            return false;
        }
    }
    let retracted = message.retracted_at.as_deref().is_some_and(|at| !at.is_empty());
    if !summary.participants.iter().any(|p| p.id == chief) || retracted {
        return false;
    }
    if group == GroupWake::Every {
        return true;
    }
    // Count persons, not participant ids: a paired device (`person`) is the
    // same human as its person, so pairing does not change the rule
    // (decision D-C). Only counts 0, 1, 2, or >=3 matter here, so track up to
    // two distinct person ids on the stack in one pass with zero allocations.
    let mut first_person: Option<&str> = None;
    let mut second_person: Option<&str> = None;
    let mut more_persons = false;
    let mut agents = 0usize;
    for p in &summary.participants {
        match p.kind {
            ParticipantKind::Human => {
                let id = p.person.as_deref().unwrap_or(&p.id);
                if first_person.is_none() || first_person == Some(id) {
                    first_person = Some(id);
                } else if second_person.is_none() || second_person == Some(id) {
                    second_person = Some(id);
                } else {
                    more_persons = true;
                }
            }
            ParticipantKind::Agent => agents = agents.saturating_add(1),
        }
    }
    let person_count = if more_persons {
        3
    } else if second_person.is_some() {
        2
    } else {
        usize::from(first_person.is_some())
    };
    if person_count == 1 && agents == 1 {
        return true;
    }
    if summary.id.starts_with("conv_dm_") && person_count.saturating_add(agents) == 2 {
        return true;
    }
    let mentioned = message.parts.iter().any(|part| match part {
        Part::Text { runs: Some(runs), .. } => {
            runs.iter().any(|run| run.mention.as_deref() == Some(chief))
        }
        _ => false,
    });
    mentioned || message.reply_to.as_ref().is_some_and(|r| is_mux_message(&r.message_id))
}

/// The plain text of a message: its text parts and the URL of each link
/// card, in part order, joined by newlines. A link card's URL is not in
/// any text part (Home and the line rule move it into the card), so
/// without it a link-only message read as empty and never reached the
/// Chief, and "<link>" then "fix this" read as just "fix this".
pub fn message_text(message: &Message) -> String {
    let mut out = String::new();
    for part in &message.parts {
        let piece = match part {
            Part::Text { text, .. } if !text.is_empty() => Some(text.as_str()),
            // A URL a text part already carries is not repeated.
            Part::LinkPreview { url, .. }
                if !url.is_empty()
                    && !message.parts.iter().any(|p| match p {
                        Part::Text { text, .. } if !text.is_empty() => text.contains(url.as_str()),
                        _ => false,
                    }) =>
            {
                Some(url.as_str())
            }
            _ => None,
        };
        if let Some(piece) = piece {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(piece);
        }
    }
    out
}

/// The prompt for a human message.
pub fn inbox_prompt(summary: &Summary, message: &Message) -> String {
    let author = summary
        .participants
        .iter()
        .find(|p| p.id == message.author)
        .map_or(message.author.as_str(), |p| p.display_name.as_str());
    format!("[conversation {} from {author}] {}", summary.id, message_text(message))
}

/// The reply key (idempotency key and client_msg_id) of a Chief turn:
/// `turn:<session>:<turn seq>`, or `turn:<session>:<epoch>:<turn seq>` after
/// a cursor_reset (a re-imported log reuses seqs).
pub fn turn_key(session_id: &str, turn_seq: u64, epoch: Option<u64>) -> String {
    match epoch {
        Some(epoch) => format!("turn:{session_id}:{epoch}:{turn_seq}"),
        None => format!("turn:{session_id}:{turn_seq}"),
    }
}

/// Trimmed text (JavaScript trim) cut to `limit` UTF-16 units with an
/// ellipsis, never splitting a surrogate pair.
pub fn excerpt(text: &str, limit: usize) -> String {
    let flat = js_trim(text);
    let prefix_limit = limit.saturating_sub(1);
    let mut units = 0usize;
    let mut cut_byte = 0usize;
    for (byte_idx, ch) in flat.char_indices() {
        let next_units = units.saturating_add(ch.len_utf16());
        if next_units <= prefix_limit {
            cut_byte = byte_idx.saturating_add(ch.len_utf8());
        }
        units = next_units;
        if units > limit {
            let head = flat.get(..cut_byte).unwrap_or("");
            let mut out = String::with_capacity(head.len().saturating_add(3));
            out.push_str(head);
            out.push('…');
            return out;
        }
    }
    flat.to_owned()
}

pub fn child_finished_prompt(child: &SessionSummary, reply: &str) -> String {
    let reply = excerpt(reply, EXCERPT);
    let reply = if reply.is_empty() { "(no reply text)".to_owned() } else { reply };
    format!(
        "{EVENT_PREFIX} child {} finished: {reply}\n({}, {}; full reply: `acpmux last {}`.) Tell the user what matters, briefly, and take the next step yourself if there is one.",
        child.name, child.harness, child.cwd, child.name
    )
}

/// The prompt for a child's permission request. Only string fields count (a
/// missing optionId prints as ""; name, else kind, else ""); rawInput is
/// canonical JSON (serde_json sorts object keys), cut to 600 UTF-16 units.
pub fn child_permission_prompt(child: &SessionSummary, request: &serde_json::Value) -> String {
    let tool_call = request.get("toolCall");
    let title = tool_call
        .and_then(|call| call.get("title"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("a tool call");
    let raw_str = tool_call.and_then(|call| call.get("rawInput")).map(|raw| raw.to_string());
    let input_prefix = raw_str.as_deref().map(|s| utf16_prefix_slice(s, EXCERPT));
    let mut options = String::new();
    for option in request.get("options").and_then(serde_json::Value::as_array).into_iter().flatten()
    {
        if !options.is_empty() {
            options.push_str(", ");
        }
        let text = |key| option.get(key).and_then(serde_json::Value::as_str);
        let label = text("name").or_else(|| text("kind")).unwrap_or("");
        let _ = write!(options, "{} ({label})", text("optionId").unwrap_or(""));
    }
    if options.is_empty() {
        options.push_str("(none)");
    }
    let input = match input_prefix {
        Some(prefix) => format!("\nInput: {prefix}"),
        None => String::new(),
    };
    format!(
        "{EVENT_PREFIX} child {} asks permission: {title}{input}\nOptions: {options}\nAnswer with `mux agents allow {} OPTION_ID` or `mux agents deny {}`. Ask the user first if it is destructive or outward-facing.",
        child.name, child.name, child.name
    )
}

/// The work card status for an acpmux session status.
pub fn work_status(status: SessionStatus) -> WorkStatus {
    match status {
        SessionStatus::Running => WorkStatus::Running,
        SessionStatus::Waiting => WorkStatus::Waiting,
        SessionStatus::Disconnected | SessionStatus::Closed => WorkStatus::Failed,
        SessionStatus::Idle | SessionStatus::Ready => WorkStatus::Done,
    }
}

/// A child turn ended: it left `running` or `waiting` (a permission,
/// answered or denied) for `ready` or `idle`.
pub fn turn_ended(before: Option<SessionStatus>, after: SessionStatus) -> bool {
    matches!(before, Some(SessionStatus::Running | SessionStatus::Waiting))
        && matches!(after, SessionStatus::Ready | SessionStatus::Idle)
}

/// A work part for a child session.
pub fn work_part(session: &str, status: WorkStatus, preview: Option<&str>) -> Part {
    Part::Work {
        session: session.to_owned(),
        host: None,
        status,
        preview: preview.filter(|p| !p.is_empty()).map(|p| excerpt(p, 200)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn wakes_as_stack_person_counter_and_remote_author_match_rules() {
        // 1 human + paired device (same person) + 1 agent => wakes without mention.
        let s: Summary = serde_json::from_value(json!({
            "id": "conv_1",
            "title": "Chief",
            "participants": [
                {"id": USER_LOCAL, "kind": "human", "display_name": "You"},
                {"id": "remote_dev1", "kind": "human", "display_name": "Phone", "person": USER_LOCAL},
                {"id": AGENT_MUX, "kind": "agent", "display_name": "Chief", "agent_class": "mux"}
            ],
            "read_cursors": {},
            "last_seq": 1,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-01T00:00:00Z", "owner": "local", "rev": 1
        }))
        .unwrap();
        let remote_ok: Message = serde_json::from_value(json!({
            "id": "m1",
            "conversation": "conv_1",
            "seq": 1,
            "client_msg_id": "cm1",
            "author": "remote_dev1",
            "created_at": "2026-01-01T00:00:00Z",
            "parts": [{"type": "text", "text": "hi"}],
            "origin": {"kind": "remote", "install": "dev1"}
        }))
        .unwrap();
        assert!(wakes(&s, &remote_ok, |_| false));

        let remote_bad: Message = serde_json::from_value(json!({
            "id": "m2",
            "conversation": "conv_1",
            "seq": 2,
            "client_msg_id": "cm2",
            "author": "remote_dev1",
            "created_at": "2026-01-01T00:00:00Z",
            "parts": [{"type": "text", "text": "hi"}],
            "origin": {"kind": "remote", "install": "dev2"}
        }))
        .unwrap();
        assert!(!wakes(&s, &remote_bad, |_| false));

        // 2 distinct humans + 1 agent requires mention or reply.
        let group: Summary = serde_json::from_value(json!({
            "id": "conv_group",
            "title": "Team",
            "participants": [
                {"id": USER_LOCAL, "kind": "human", "display_name": "You"},
                {"id": "user_other", "kind": "human", "display_name": "Alice"},
                {"id": AGENT_MUX, "kind": "agent", "display_name": "Chief", "agent_class": "mux"}
            ],
            "read_cursors": {},
            "last_seq": 1,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-01T00:00:00Z", "owner": "local", "rev": 1
        }))
        .unwrap();
        let plain: Message = serde_json::from_value(json!({
            "id": "m3",
            "conversation": "conv_group",
            "seq": 1,
            "client_msg_id": "cm1",
            "author": USER_LOCAL,
            "created_at": "2026-01-01T00:00:00Z",
            "parts": [{"type": "text", "text": "hello"}]
        }))
        .unwrap();
        assert!(!wakes(&group, &plain, |_| false));
        let reply: Message = serde_json::from_value(json!({
            "id": "m4",
            "conversation": "conv_group",
            "seq": 2,
            "client_msg_id": "cm2",
            "author": USER_LOCAL,
            "created_at": "2026-01-01T00:00:00Z",
            "parts": [{"type": "text", "text": "hello"}],
            "reply_to": {"message_id": "mux_1", "part_index": 0}
        }))
        .unwrap();
        assert!(wakes(&group, &reply, |id| id == "mux_1"));
    }

    #[test]
    fn message_text_dedups_link_preview_and_excerpt_respects_utf16() {
        let m: Message = serde_json::from_value(json!({
            "id": "m1",
            "conversation": "c1",
            "seq": 1,
            "client_msg_id": "cm1",
            "author": USER_LOCAL,
            "created_at": "2026-01-01T00:00:00Z",
            "parts": [
                {"type": "text", "text": "see https://a.example"},
                {"type": "link_preview", "url": "https://a.example"},
                {"type": "link_preview", "url": "https://b.example"}
            ]
        }))
        .unwrap();
        assert_eq!(message_text(&m), "see https://a.example\nhttps://b.example");
        assert_eq!(excerpt("  a🚀b  ", 4), "a🚀b");
        assert_eq!(excerpt("  a🚀bc  ", 4), "a🚀…");
        assert_eq!(excerpt("  a🚀bc  ", 3), "a…");
    }
}
