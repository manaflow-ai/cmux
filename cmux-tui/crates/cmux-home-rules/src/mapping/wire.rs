//! The owners' wire rows as the daemon sends them (CmuxNextDaemon `Conversations/` and
//! `CloudConversations/`): snake_case, read leniently where the Swift decoders are.
//!
//! cmux-conversation (`src/types.rs`) models the same rows on the daemon side; this crate takes no
//! dependency on it, so these are the read-only subset the mapping needs.

use serde::{Deserialize, Serialize};
use serde_json::Value;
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

fn lenient_string<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    struct LenientStr;
    impl<'de> serde::de::Visitor<'de> for LenientStr {
        type Value = Option<String>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("any JSON value")
        }
        fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Some(v.to_owned()))
        }
        fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
            Ok(Some(v))
        }
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }
    }
    deserializer.deserialize_any(LenientStr)
}

fn lenient_settings<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Settings>, D::Error> {
    struct LenientSettings;
    impl<'de> serde::de::Visitor<'de> for LenientSettings {
        type Value = Option<Settings>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("any JSON value")
        }
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            let mut wake_policy = None;
            while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                if k.as_ref() == "wake_policy" {
                    wake_policy = map.next_value::<LenientStringBox>()?.0;
                } else {
                    let _ = map.next_value::<serde::de::IgnoredAny>()?;
                }
            }
            Ok(Some(Settings { wake_policy }))
        }
    }
    struct LenientStringBox(Option<String>);
    impl<'de> Deserialize<'de> for LenientStringBox {
        fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            lenient_string(deserializer).map(Self)
        }
    }
    deserializer.deserialize_any(LenientSettings)
}

/// `ConversationSummary.Settings`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    #[serde(default, deserialize_with = "lenient_string")]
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
    #[serde(default, deserialize_with = "lenient_settings")]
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
