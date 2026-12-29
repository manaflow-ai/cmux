//! Owned-move mappers for [`super::core`]: move `String` and `Vec` fields straight out of
//! deserialized wire structs instead of cloning every message field on `conversationPage`,
//! `historyPage`, `threadPage`, and `summary` ops.

use super::core::date_or_past;
use super::home::{
    self, AttachmentRef, DerivedImage, LinkPreview, Mention, MessagePart, PartRef, Reaction,
    ReactionKind, ThreadInfo, WireQuestion, WorkRef,
};
use super::wire::{self, Part};
use super::{Identity, author_owned, parse_date};
use serde_json::Value;

const TAPBACK_SET: &[&str] = home::TAPBACKS;

fn date_opt(text: Option<&str>) -> Option<f64> {
    text.and_then(parse_date)
}

fn derived_owned(image: wire::DerivedImage) -> DerivedImage {
    DerivedImage { hash: image.hash, mime_type: image.mime_type, byte_count: image.byte_count }
}

fn attachment_ref_owned(attachment: wire::Attachment) -> AttachmentRef {
    AttachmentRef {
        hash: attachment.hash,
        name: attachment.name,
        mime_type: attachment.mime_type,
        byte_count: attachment.byte_count,
        width: attachment.width,
        height: attachment.height,
        duration_ms: attachment.duration_ms,
        poster: attachment.poster.map(derived_owned),
        preview: attachment.preview.map(derived_owned),
    }
}

pub(crate) fn participant_owned(
    participant: wire::Participant,
    chief_name: &str,
) -> home::Participant {
    let is_agent = participant.kind == "agent";
    let is_chief = is_agent && participant.agent_class.as_deref() == Some("mux");
    home::Participant::new(
        participant.id,
        if is_agent { "agent" } else { "human" },
        if is_chief { chief_name.to_owned() } else { participant.display_name },
        is_agent.then_some(if is_chief { "chief" } else { "agent" }),
    )
}

pub(crate) fn part_owned(part: Part) -> (MessagePart, Option<Value>) {
    let mapped = match part {
        Part::Text { text, runs } => {
            let mentions = if runs.is_empty() {
                Vec::new()
            } else {
                runs.into_iter()
                    .filter_map(|run| {
                        run.mention.map(|participant| Mention {
                            start: run.start,
                            length: run.length,
                            participant,
                        })
                    })
                    .collect()
            };
            MessagePart::Text { text, mentions }
        }
        Part::Work { session, host, status, preview } => {
            let title = session.clone();
            let status = if ["running", "waiting", "done", "failed"].contains(&status.as_str()) {
                status
            } else {
                "running".into()
            };
            MessagePart::Work { work: WorkRef { session, host, title, status, preview } }
        }
        Part::Attachment(attachment) => {
            MessagePart::Attachment { attachment: attachment_ref_owned(attachment) }
        }
        Part::LinkPreview(link) => MessagePart::LinkPreview {
            link: LinkPreview {
                url: link.url,
                title: link.title,
                site: link.site,
                image: link.image.map(derived_owned),
            },
        },
        Part::Unknown { kind, payload } if kind == "question" => {
            return (MessagePart::text("question"), Some(payload));
        }
        Part::Unknown { kind, mut payload } if kind == "widget" => {
            let fallback = payload.as_object_mut().and_then(|map| match map.remove("fallback") {
                Some(Value::String(s)) if !s.is_empty() => Some(s),
                _ => None,
            });
            match fallback {
                Some(s) => MessagePart::text(s),
                None => {
                    let pt = Part::Unknown { kind, payload }.plain_text();
                    MessagePart::text(pt)
                }
            }
        }
        other @ Part::Unknown { .. } => MessagePart::text(other.plain_text()),
    };
    (mapped, None)
}

fn reaction_owned(reaction: wire::Reaction, identity: Option<&Identity>) -> Reaction {
    let kind = match reaction.kind {
        wire::ReactionKind::Tapback(value) if TAPBACK_SET.contains(&value.as_str()) => {
            ReactionKind::Tapback { tapback: value }
        }
        wire::ReactionKind::Tapback(value) | wire::ReactionKind::Emoji(value) => {
            ReactionKind::Emoji { emoji: value }
        }
    };
    Reaction {
        author: author_owned(identity, reaction.author),
        part_index: reaction.part_index,
        kind,
    }
}

fn thread_info_owned(
    thread: Option<wire::ThreadObject>,
    identity: Option<&Identity>,
) -> Option<ThreadInfo> {
    let thread = thread?;
    let (resolved_at_seq, resolved_by) = match thread.resolved {
        Some(resolved) => (resolved.seq, Some(author_owned(identity, resolved.by))),
        None => (None, None),
    };
    Some(ThreadInfo {
        title: thread.title,
        owner: thread.owner.map(|owner| author_owned(identity, owner)),
        resolved_at_seq,
        resolved_by,
    })
}

pub(crate) fn message_owned(message: wire::Message, identity: Option<&Identity>) -> home::Message {
    let mut questions = Vec::new();
    let mut parts = Vec::with_capacity(message.parts.len());
    for (index, wire_part) in message.parts.into_iter().enumerate() {
        let (mut mapped, question) = part_owned(wire_part);
        if let Some(payload) = question {
            questions.push(WireQuestion { part_index: index, payload });
        }
        if let (Some(identity), MessagePart::Text { mentions, .. }) = (identity, &mut mapped) {
            for mention in mentions {
                let prev = std::mem::take(&mut mention.participant);
                mention.participant = author_owned(Some(identity), prev);
            }
        }
        parts.push(mapped);
    }
    let created_at = date_or_past(&message.created_at);
    let edited_at = date_opt(message.edited_at.as_deref());
    let retracted_at = date_opt(message.retracted_at.as_deref());
    let reactions = if message.reactions.is_empty() {
        Vec::new()
    } else {
        message.reactions.into_iter().map(|r| reaction_owned(r, identity)).collect()
    };
    let thread_root = message
        .thread_root
        .or_else(|| message.reply_to.as_ref().map(|reply| reply.message_id.clone()));
    let reply_to = message
        .reply_to
        .map(|reply| PartRef { message: reply.message_id, part_index: reply.part_index });
    home::Message {
        id: message.id,
        conversation: message.conversation,
        seq: message.seq,
        client_message_id: message.client_msg_id,
        author: author_owned(identity, message.author),
        parts,
        created_at,
        edited_at,
        retracted_at,
        reactions,
        reply_to,
        thread_root,
        thread: thread_info_owned(message.thread, identity),
        wire_questions: questions,
    }
}

pub(crate) fn summary_owned(summary: wire::Summary, chief_name: &str) -> home::Summary {
    let created_at = date_or_past(&summary.created_at);
    let updated_at = date_or_past(&summary.updated_at);
    let owner = if summary.owner == "cloud" { "cloud" } else { "local" }.into();
    home::Summary {
        id: summary.id,
        owner,
        title: summary.title,
        participants: summary
            .participants
            .into_iter()
            .map(|p| participant_owned(p, chief_name))
            .collect(),
        last_seq: summary.last_seq,
        rev: summary.rev,
        created_at,
        updated_at,
        last_message: summary.last_message.map(|m| message_owned(m, None)),
        read_cursors: summary.read_cursors.into_iter().collect(),
        read_cursor_times: Vec::new(),
        pin_rank: None,
        muted: false,
        mention_count: 0,
        declared_kind: None,
        member_count: None,
        chief_replies: None,
        channel_chief: None,
    }
}

pub(crate) fn thread_owned(
    summary: wire::ThreadSummary,
    identity: Option<&Identity>,
) -> home::ThreadSummary {
    let last_reply_at = date_opt(summary.last_reply_at.as_deref());
    home::ThreadSummary {
        root: summary.root,
        reply_count: summary.reply_count,
        last_reply_seq: summary.last_reply_seq,
        last_reply_at,
        authors: summary.authors.into_iter().map(|id| author_owned(identity, id)).collect(),
    }
}

pub(crate) fn thread_page_owned(
    page: wire::ThreadPage,
    identity: Option<&Identity>,
) -> home::ThreadPage {
    home::ThreadPage {
        root: message_owned(page.root, identity),
        replies: page.replies.into_iter().map(|m| message_owned(m, identity)).collect(),
        has_more: page.has_more,
        summary: thread_owned(page.thread, identity),
    }
}
