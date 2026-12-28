//! The owners' wire rows as the daemon sends them (CmuxNextDaemon `Conversations/` and
//! `CloudConversations/`): snake_case, read leniently where the Swift decoders are.
//!
//! cmux-conversation (`src/types.rs`) models the same rows on the daemon side; this crate takes no
//! dependency on it, so these are the read-only subset the mapping needs.

use super::lenient;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::borrow::Cow;
use std::collections::BTreeMap;

/// `ConversationParticipant`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Participant {
    pub id: String,
    /// `human`, `agent` or `address`.
    pub kind: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_class: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_session: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_user: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left_at: Option<String>,
}

/// `ConversationTextRun`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TextRun {
    pub start: i64,
    pub length: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mention: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link: Option<String>,
}

/// `ConversationDerivedImage`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DerivedImage {
    pub hash: String,
    pub mime_type: String,
    pub byte_count: i64,
}

/// `ConversationAttachment`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attachment {
    pub hash: String,
    pub name: String,
    pub mime_type: String,
    pub byte_count: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poster: Option<DerivedImage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview: Option<DerivedImage>,
}

/// `StoredConversationAttachment`: what the owner stored for an upload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredAttachment {
    pub hash: String,
    pub mime_type: String,
    pub byte_count: i64,
    #[serde(default)]
    pub poster: Option<DerivedImage>,
    #[serde(default)]
    pub preview: Option<DerivedImage>,
}

/// `ConversationLinkPreview`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkPreview {
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub site: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<DerivedImage>,
}

/// `ConversationPart`, tagged by `type`.
#[derive(Debug, Clone, PartialEq)]
pub enum Part {
    Text {
        text: String,
        runs: Vec<TextRun>,
    },
    Work {
        session: String,
        host: Option<String>,
        status: String,
        preview: Option<String>,
    },
    Attachment(Attachment),
    LinkPreview(LinkPreview),
    /// A part this build does not know: its type and the whole object.
    Unknown {
        kind: String,
        payload: Value,
    },
}

impl Part {
    /// `ConversationPart.plainText`.
    pub fn plain_text(&self) -> String {
        match self {
            Part::Text { text, .. } => text.clone(),
            Part::Work { session, status, preview, .. } => {
                preview.clone().unwrap_or_else(|| format!("{session} {status}"))
            }
            Part::Attachment(attachment) => attachment.name.clone(),
            Part::LinkPreview(link) => link.title.clone().unwrap_or_else(|| link.url.clone()),
            Part::Unknown { kind, payload } => match payload.get("url") {
                Some(Value::String(url)) if !url.is_empty() => url.clone(),
                _ => kind.clone(),
            },
        }
    }
}

fn decode_part_from_map<E: serde::de::Error>(mut fields: Map<String, Value>) -> Result<Part, E> {
    let kind = fields
        .get("type")
        .and_then(Value::as_str)
        .ok_or_else(|| E::custom("a part without a type"))?
        .to_string();
    let take = |map: &mut Map<String, Value>, name: &str| map.remove(name).unwrap_or(Value::Null);
    match kind.as_str() {
        "text" => {
            let text = serde_json::from_value(take(&mut fields, "text")).map_err(E::custom)?;
            let runs = match take(&mut fields, "runs") {
                Value::Null => Vec::new(),
                runs => serde_json::from_value(runs).map_err(E::custom)?,
            };
            Ok(Part::Text { text, runs })
        }
        "work" => Ok(Part::Work {
            session: serde_json::from_value(take(&mut fields, "session")).map_err(E::custom)?,
            host: serde_json::from_value(take(&mut fields, "host")).map_err(E::custom)?,
            status: serde_json::from_value(take(&mut fields, "status")).map_err(E::custom)?,
            preview: serde_json::from_value(take(&mut fields, "preview")).map_err(E::custom)?,
        }),
        "attachment" => {
            Ok(Part::Attachment(serde_json::from_value(Value::Object(fields)).map_err(E::custom)?))
        }
        "link_preview" => {
            Ok(Part::LinkPreview(serde_json::from_value(Value::Object(fields)).map_err(E::custom)?))
        }
        _ => Ok(Part::Unknown { kind, payload: Value::Object(fields) }),
    }
}

struct PartVisitor;

impl<'de> serde::de::Visitor<'de> for PartVisitor {
    type Value = Part;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a conversation part object")
    }

    fn visit_map<A: serde::de::MapAccess<'de>>(self, mut map: A) -> Result<Part, A::Error> {
        use serde::de::{Error, IgnoredAny};

        let Some(first_key) = map.next_key::<Cow<'de, str>>()? else {
            return Err(A::Error::custom("a part without a type"));
        };
        if first_key.as_ref() == "type" {
            let first_val = map.next_value::<Value>()?;
            if let Some(kind) = first_val.as_str() {
                match kind {
                    "text" => {
                        let mut text: Option<String> = None;
                        let mut runs: Option<Vec<TextRun>> = None;
                        while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                            match k.as_ref() {
                                "type" => return Err(A::Error::duplicate_field("type")),
                                "text" => text = Some(map.next_value()?),
                                "runs" => runs = map.next_value()?,
                                _ => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        let text = text.ok_or_else(|| A::Error::missing_field("text"))?;
                        return Ok(Part::Text { text, runs: runs.unwrap_or_default() });
                    }
                    "work" => {
                        let mut session: Option<String> = None;
                        let mut host: Option<String> = None;
                        let mut status: Option<String> = None;
                        let mut preview: Option<String> = None;
                        while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                            match k.as_ref() {
                                "type" => return Err(A::Error::duplicate_field("type")),
                                "session" => session = Some(map.next_value()?),
                                "host" => host = map.next_value()?,
                                "status" => status = Some(map.next_value()?),
                                "preview" => preview = map.next_value()?,
                                _ => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        return Ok(Part::Work {
                            session: session.ok_or_else(|| A::Error::missing_field("session"))?,
                            host,
                            status: status.ok_or_else(|| A::Error::missing_field("status"))?,
                            preview,
                        });
                    }
                    "attachment" => {
                        let mut hash: Option<String> = None;
                        let mut name: Option<String> = None;
                        let mut mime_type: Option<String> = None;
                        let mut byte_count: Option<i64> = None;
                        let mut width: Option<i64> = None;
                        let mut height: Option<i64> = None;
                        let mut duration_ms: Option<i64> = None;
                        let mut poster: Option<DerivedImage> = None;
                        let mut preview: Option<DerivedImage> = None;
                        while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                            match k.as_ref() {
                                "type" => return Err(A::Error::duplicate_field("type")),
                                "hash" => hash = Some(map.next_value()?),
                                "name" => name = Some(map.next_value()?),
                                "mime_type" => mime_type = Some(map.next_value()?),
                                "byte_count" => byte_count = Some(map.next_value()?),
                                "width" => width = map.next_value()?,
                                "height" => height = map.next_value()?,
                                "duration_ms" => duration_ms = map.next_value()?,
                                "poster" => poster = map.next_value()?,
                                "preview" => preview = map.next_value()?,
                                _ => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        return Ok(Part::Attachment(Attachment {
                            hash: hash.ok_or_else(|| A::Error::missing_field("hash"))?,
                            name: name.ok_or_else(|| A::Error::missing_field("name"))?,
                            mime_type: mime_type
                                .ok_or_else(|| A::Error::missing_field("mime_type"))?,
                            byte_count: byte_count
                                .ok_or_else(|| A::Error::missing_field("byte_count"))?,
                            width,
                            height,
                            duration_ms,
                            poster,
                            preview,
                        }));
                    }
                    "link_preview" => {
                        let mut url: Option<String> = None;
                        let mut title: Option<String> = None;
                        let mut site: Option<String> = None;
                        let mut image: Option<DerivedImage> = None;
                        while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                            match k.as_ref() {
                                "type" => return Err(A::Error::duplicate_field("type")),
                                "url" => url = Some(map.next_value()?),
                                "title" => title = map.next_value()?,
                                "site" => site = map.next_value()?,
                                "image" => image = map.next_value()?,
                                _ => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        return Ok(Part::LinkPreview(LinkPreview {
                            url: url.ok_or_else(|| A::Error::missing_field("url"))?,
                            title,
                            site,
                            image,
                        }));
                    }
                    _ => {}
                }
            }
            let mut fields = Map::new();
            fields.insert(first_key.into_owned(), first_val);
            while let Some((k, v)) = map.next_entry::<String, Value>()? {
                fields.insert(k, v);
            }
            return decode_part_from_map(fields);
        }
        // Fallback when `type` is not the first JSON key.
        let mut fields = Map::new();
        fields.insert(first_key.into_owned(), map.next_value()?);
        while let Some((k, v)) = map.next_entry::<String, Value>()? {
            fields.insert(k, v);
        }
        decode_part_from_map(fields)
    }
}

impl<'de> Deserialize<'de> for Part {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_map(PartVisitor)
    }
}

impl Serialize for Part {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        match self {
            Part::Text { text, runs } => {
                let len = if runs.is_empty() { 2 } else { 3 };
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "text")?;
                map.serialize_entry("text", text)?;
                if !runs.is_empty() {
                    map.serialize_entry("runs", runs)?;
                }
                map.end()
            }
            Part::Work { session, host, status, preview } => {
                let len = 3 + usize::from(host.is_some()) + usize::from(preview.is_some());
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "work")?;
                map.serialize_entry("session", session)?;
                if let Some(host) = host {
                    map.serialize_entry("host", host)?;
                }
                map.serialize_entry("status", status)?;
                if let Some(preview) = preview {
                    map.serialize_entry("preview", preview)?;
                }
                map.end()
            }
            Part::Attachment(a) => {
                let len = 5
                    + usize::from(a.width.is_some())
                    + usize::from(a.height.is_some())
                    + usize::from(a.duration_ms.is_some())
                    + usize::from(a.poster.is_some())
                    + usize::from(a.preview.is_some());
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "attachment")?;
                map.serialize_entry("hash", &a.hash)?;
                map.serialize_entry("name", &a.name)?;
                map.serialize_entry("mime_type", &a.mime_type)?;
                map.serialize_entry("byte_count", &a.byte_count)?;
                if let Some(width) = &a.width {
                    map.serialize_entry("width", width)?;
                }
                if let Some(height) = &a.height {
                    map.serialize_entry("height", height)?;
                }
                if let Some(duration_ms) = &a.duration_ms {
                    map.serialize_entry("duration_ms", duration_ms)?;
                }
                if let Some(poster) = &a.poster {
                    map.serialize_entry("poster", poster)?;
                }
                if let Some(preview) = &a.preview {
                    map.serialize_entry("preview", preview)?;
                }
                map.end()
            }
            Part::LinkPreview(l) => {
                let len = 2
                    + usize::from(l.title.is_some())
                    + usize::from(l.site.is_some())
                    + usize::from(l.image.is_some());
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "link_preview")?;
                map.serialize_entry("url", &l.url)?;
                if let Some(title) = &l.title {
                    map.serialize_entry("title", title)?;
                }
                if let Some(site) = &l.site {
                    map.serialize_entry("site", site)?;
                }
                if let Some(image) = &l.image {
                    map.serialize_entry("image", image)?;
                }
                map.end()
            }
            Part::Unknown { payload, .. } => payload.serialize(serializer),
        }
    }
}

/// `ConversationReactionKind`: `{"tapback": ...}` or `{"emoji": ...}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReactionKind {
    Tapback(String),
    Emoji(String),
}

/// `ConversationReaction`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Reaction {
    pub author: String,
    #[serde(default)]
    pub part_index: i64,
    pub kind: ReactionKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
}

/// `ConversationPartRef`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PartRef {
    pub message_id: String,
    pub part_index: i64,
}

/// `ConversationThreadObject.Resolved`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Resolved {
    pub by: String,
    #[serde(default)]
    pub at: Option<String>,
    #[serde(default)]
    pub seq: Option<u64>,
}

/// `ConversationThreadObject`: a thread's title, owner and resolution, on its root.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadObject {
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(default)]
    pub resolved: Option<Resolved>,
}

/// `ConversationMessage`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub conversation: String,
    pub seq: u64,
    pub client_msg_id: String,
    pub author: String,
    pub parts: Vec<Part>,
    pub created_at: String,
    #[serde(default)]
    pub edited_at: Option<String>,
    #[serde(default)]
    pub retracted_at: Option<String>,
    #[serde(default)]
    pub reactions: Vec<Reaction>,
    #[serde(default)]
    pub reply_to: Option<PartRef>,
    #[serde(default)]
    pub thread_root: Option<String>,
    #[serde(default)]
    pub thread: Option<ThreadObject>,
}

/// `ConversationSummary.Settings`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    #[serde(default, deserialize_with = "lenient")]
    pub wake_policy: Option<String>,
}

/// `ConversationSummary`: a conversation's head.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Summary {
    pub id: String,
    #[serde(default = "local_owner")]
    pub owner: String,
    pub title: String,
    pub participants: Vec<Participant>,
    pub last_seq: u64,
    pub rev: u64,
    pub created_at: String,
    pub updated_at: String,
    #[serde(default)]
    pub last_message: Option<Message>,
    #[serde(default)]
    pub read_cursors: BTreeMap<String, u64>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub state: Option<String>,
    #[serde(default)]
    pub member_count: Option<i64>,
    /// `settings` read with `try?`: a wrong shape is no settings.
    #[serde(default, deserialize_with = "lenient")]
    pub settings: Option<Settings>,
    #[serde(default)]
    pub channel_chief: Option<String>,
}

fn local_owner() -> String {
    "local".into()
}

/// `ConversationThreadSummary`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadSummary {
    pub root: String,
    pub reply_count: i64,
    #[serde(default)]
    pub last_reply_seq: Option<u64>,
    #[serde(default)]
    pub last_reply_at: Option<String>,
    #[serde(default)]
    pub authors: Vec<String>,
}

/// `ConversationThread`: one thread page.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ThreadPage {
    pub root: Message,
    pub replies: Vec<Message>,
    #[serde(default)]
    pub has_more: bool,
    pub thread: ThreadSummary,
}

/// `CloudInboxEntry`: the account's own row for a cloud conversation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxEntry {
    pub conversation: String,
    pub rev: u64,
    #[serde(default = "group_kind")]
    pub kind: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub last_seq: u64,
    #[serde(default)]
    pub last_at: String,
    #[serde(default)]
    pub preview: String,
    #[serde(default)]
    pub dm_peer: Option<String>,
    #[serde(default)]
    pub removed: bool,
    #[serde(default)]
    pub unread: u64,
    #[serde(default)]
    pub mentions: u64,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub pin_position: Option<i64>,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub muted_until: Option<u64>,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub marked_unread: bool,
}

fn group_kind() -> String {
    "group".into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn part_round_trips_both_type_first_and_out_of_order() -> Result<(), serde_json::Error> {
        let parts = vec![
            Part::Text {
                text: "hello @chief".into(),
                runs: vec![TextRun {
                    start: 6,
                    length: 6,
                    mention: Some("chief".into()),
                    link: None,
                }],
            },
            Part::Text { text: "plain".into(), runs: Vec::new() },
            Part::Work {
                session: "s1".into(),
                host: Some("worker-1".into()),
                status: "running".into(),
                preview: Some("building".into()),
            },
            Part::Attachment(Attachment {
                hash: "abc".into(),
                name: "shot.png".into(),
                mime_type: "image/png".into(),
                byte_count: 1024,
                width: Some(800),
                height: Some(600),
                duration_ms: None,
                poster: None,
                preview: Some(DerivedImage {
                    hash: "prev".into(),
                    mime_type: "image/jpeg".into(),
                    byte_count: 128,
                }),
            }),
            Part::LinkPreview(LinkPreview {
                url: "https://example.com".into(),
                title: Some("Example".into()),
                site: Some("example.com".into()),
                image: None,
            }),
            Part::Unknown {
                kind: "future_widget".into(),
                payload: json!({"type": "future_widget", "url": "https://x.test", "extra": 7}),
            },
        ];
        for part in &parts {
            let encoded = serde_json::to_string(part)?;
            let decoded: Part = serde_json::from_str(&encoded)?;
            assert_eq!(&decoded, part);
        }
        // Out-of-order keys (fallback path) match fast path identically.
        let ooo_text: Part =
            serde_json::from_str(r#"{"runs":null,"text":"late type","type":"text"}"#)?;
        assert_eq!(ooo_text, Part::Text { text: "late type".into(), runs: Vec::new() });
        let ooo_unknown: Part = serde_json::from_str(r#"{"extra":9,"type":"custom_card"}"#)?;
        assert_eq!(
            ooo_unknown,
            Part::Unknown {
                kind: "custom_card".into(),
                payload: json!({"extra": 9, "type": "custom_card"}),
            }
        );
        Ok(())
    }

    #[test]
    fn repeated_type_key_rejects_typed_and_matches_value_path_in_history_page()
    -> Result<(), Box<dyn std::error::Error>> {
        let dup_part =
            r#"{"type":"text","text":"hello","type":"link_preview","url":"https://example.com"}"#;
        assert!(serde_json::from_str::<Part>(dup_part).is_err());

        let req_bytes = format!(
            r#"{{"page":{{"messages":[{{"id":"m1","conversation":"c1","seq":1,"client_msg_id":"cm1","author":"u1","parts":[{dup_part}],"created_at":"2026-01-01T00:00:00Z"}}],"threads":[]}}}}"#,
        );
        let from_bytes: Value = serde_json::from_slice(&crate::ops::call_json(
            "mapping.historyPage",
            req_bytes.as_bytes(),
        )?)?;
        let req_value: Value = serde_json::from_str(&req_bytes)?;
        let from_value = crate::ops::call("mapping.historyPage", &req_value)?;
        assert_eq!(from_bytes, from_value);
        // Verify the resolved part is LinkPreview (last `type` wins), not Text.
        let part_json = from_bytes
            .get("messages")
            .and_then(|m| m.get(0))
            .and_then(|m| m.get("parts"))
            .and_then(|p| p.get(0));
        assert!(
            part_json.and_then(|p| p.get("linkPreview")).is_some(),
            "expected linkPreview part, got {part_json:?}"
        );

        // Unknown first `type` overridden by a later known `type` also resolves last-value-wins.
        let dup_unknown: Part =
            serde_json::from_str(r#"{"type":"future_widget","text":"later","type":"text"}"#)?;
        assert_eq!(dup_unknown, Part::Text { text: "later".into(), runs: Vec::new() });
        Ok(())
    }
}
