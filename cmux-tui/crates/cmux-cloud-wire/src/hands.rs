//! Chief hands (cmuxterm-hq docs/design/chief-hands.md; backend hand-levels.ts, hand-routes.ts):
//! the owner's hands and their permission levels, the requests that wait for
//! the owner, the user socket's hand frames, and the texts a person's app
//! signs. Sans-I/O like the rest of this crate: `cmux cloud hands` (cmux-tui
//! `cli/cloud_hands.rs`) does the HTTP and the socket, and the macOS app only
//! signs and shows.
//!
//! The user socket (`/v1/wire/user`, `cmux.wire/1`) is read for two frames:
//! `hand-approval-pending {hand, id, summary, at}` and
//! `hand-approval-settled {hand, id, outcome}`. They are ephemeral (no
//! replay), so each subscribe answer (`snapshot`) asks for the waiting list
//! again ([`tracker::Tracker`] merges the two).

pub mod tracker;

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The user socket's path on the API Worker.
pub const USER_SOCKET_PATH: &str = "/v1/wire/user";
/// The socket's subprotocol.
pub const SUBPROTOCOL: &str = "cmux.wire.v1";
/// The frame that answers `welcome`.
pub const SUBSCRIBE: &str = r#"{"t":"subscribe"}"#;
/// The server's refusal of a level change without a valid presence proof.
pub const LEVEL_REFUSED: &str = "hand.level_refused";
/// The refusals that mean the request ended already: the banner goes.
pub const ANSWERED_CODES: [&str; 3] =
    ["hand.approval_answered", "hand.approval_not_found", "hand.not_found"];
/// The longest summary line.
pub const SUMMARY_LIMIT: usize = 300;

/// A hand's permission level. The owner sets it; a raise (to a looser level)
/// needs the owner's presence proof, a lower needs none.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HandLevel {
    Full,
    Auto,
    Ask,
    ReadOnly,
}

impl HandLevel {
    /// The level a server or caller names, else none.
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "full" => Self::Full,
            "auto" => Self::Auto,
            "ask" => Self::Ask,
            "read-only" => Self::ReadOnly,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Full => "full",
            Self::Auto => "auto",
            Self::Ask => "ask",
            Self::ReadOnly => "read-only",
        }
    }

    /// Stricter to looser, as the server ranks them.
    fn rank(self) -> u8 {
        match self {
            Self::ReadOnly => 0,
            Self::Ask => 1,
            Self::Auto => 2,
            Self::Full => 3,
        }
    }

    /// Whether `self` to `to` loosens the hand.
    pub fn is_raise(self, to: Self) -> bool {
        to.rank() > self.rank()
    }
}

/// The profile a hand was paired with; an owner default level applies per profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HandProfile {
    Sandbox,
    Mac,
}

impl HandProfile {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "sandbox" => Some(Self::Sandbox),
            "mac" => Some(Self::Mac),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Sandbox => "sandbox",
            Self::Mac => "mac",
        }
    }
}

/// A hand id the client accepts in a path or a signed text: `hand_` and 20
/// base32 characters (backend hand-routes.ts).
pub fn is_hand_id(id: &str) -> bool {
    id.strip_prefix("hand_").is_some_and(|tail| {
        tail.len() == 20
            && tail.bytes().all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
    })
}

/// An approval id: 36 characters of lowercase hex and `-` (a UUID).
pub fn is_approval_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b) || b == b'-')
}

/// A level challenge's nonce: 16 to 128 lowercase hex characters.
pub fn is_nonce(nonce: &str) -> bool {
    (16..=128).contains(&nonce.len())
        && nonce.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// One of the owner's hands (`GET /v1/hands`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HandSummary {
    pub hand: String,
    pub name: String,
    pub profile: Option<HandProfile>,
    pub online: bool,
    pub level: Option<HandLevel>,
    pub pending_approvals: Option<i64>,
}

impl HandSummary {
    /// One row; none without a `hand` string. A field of another type, or a
    /// level or profile this build does not know, reads as absent.
    pub fn from_value(row: &Value) -> Option<Self> {
        let hand = row.get("hand")?.as_str()?.to_owned();
        let text = |key: &str| row.get(key).and_then(Value::as_str);
        Some(Self {
            hand,
            name: text("name").unwrap_or_default().to_owned(),
            profile: text("profile").and_then(HandProfile::parse),
            online: row.get("online").and_then(Value::as_bool).unwrap_or(false),
            level: text("level").and_then(HandLevel::parse),
            pending_approvals: row.get("pending_approvals").and_then(Value::as_i64),
        })
    }

    /// The list `GET /v1/hands` answers; none when it is not an array of rows.
    pub fn list(value: &Value) -> Option<Vec<Self>> {
        value.as_array()?.iter().map(Self::from_value).collect()
    }

    /// The name people see: the hand's name, else its id.
    pub fn display_name(&self) -> &str {
        if self.name.is_empty() { &self.hand } else { &self.name }
    }

    /// Whether the launch read asks for its waiting requests (an unknown count asks).
    pub fn may_wait(&self) -> bool {
        self.pending_approvals.unwrap_or(1) > 0
    }
}

/// A hand request that waits for the owner (`hand-approval-pending`, or the
/// launch read `GET /v1/hands/<hand>/approvals`).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HandApproval {
    pub hand: String,
    pub id: String,
    /// What the hand asks to do, as one line ([`describe`]).
    pub summary: String,
    /// When it was asked, in ms since the epoch.
    pub at: f64,
    /// The banner id and the tracker's key ([`approval_key`]).
    pub key: String,
}

impl HandApproval {
    /// Parses one approval object; `fallback` is the list's hand for the
    /// launch read, `now_ms` the time of one without `at`.
    pub fn from_value(object: &Value, fallback: Option<&str>, now_ms: f64) -> Option<Self> {
        let hand = object.get("hand").and_then(Value::as_str).or(fallback)?;
        let id = object.get("id").and_then(Value::as_str)?;
        if !is_hand_id(hand) || !is_approval_id(id) {
            return None;
        }
        Some(Self {
            hand: hand.to_owned(),
            id: id.to_owned(),
            summary: describe(object.get("summary")),
            at: object.get("at").and_then(Value::as_f64).unwrap_or(now_ms),
            key: approval_key(hand, id),
        })
    }

    /// The waiting requests of `hand` in a list answer (rows that do not parse are skipped).
    pub fn list(value: &Value, hand: &str, now_ms: f64) -> Vec<Self> {
        value
            .as_array()
            .map(|rows| {
                rows.iter().filter_map(|row| Self::from_value(row, Some(hand), now_ms)).collect()
            })
            .unwrap_or_default()
    }
}

/// The banner id of one approval.
pub fn approval_key(hand: &str, id: &str) -> String {
    format!("hand-approval.{hand}.{id}")
}

fn push_limited(out: &mut String, left: &mut usize, text: &str) {
    if *left == 0 || text.is_empty() {
        return;
    }
    if text.is_ascii() {
        let take = text.len().min(*left);
        if let Some(prefix) = text.get(..take) {
            out.push_str(prefix);
            *left -= take;
        }
        return;
    }
    for ch in text.chars() {
        if *left == 0 {
            break;
        }
        out.push(ch);
        *left -= 1;
    }
}

fn push_plain_limited(out: &mut String, left: &mut usize, value: &Value) {
    if *left == 0 {
        return;
    }
    if let Some(text) = value.as_str() {
        push_limited(out, left, text);
    } else {
        let rendered = value.to_string();
        push_limited(out, left, &rendered);
    }
}

fn array_has_non_empty_join(items: &[Value]) -> bool {
    items.len() >= 2
        || items.first().is_some_and(|v| !matches!(v, Value::String(s) if s.is_empty()))
}

/// One line from the hand's summary: `action` and its argv, title, paths or
/// prompt; a plain string as it is; at most [`SUMMARY_LIMIT`] characters.
pub fn describe(summary: Option<&Value>) -> String {
    match summary {
        Some(Value::Object(object)) => {
            let action = object.get("action").and_then(Value::as_str).unwrap_or_default();
            let mut out = String::new();
            let mut left = SUMMARY_LIMIT;
            push_limited(&mut out, &mut left, action);

            enum Detail<'a> {
                Items(&'a [Value], &'static str),
                Text(&'a str),
                Empty,
            }
            let detail = if let Some(items) = object.get("argv").and_then(Value::as_array) {
                Detail::Items(items.as_slice(), " ")
            } else if let Some(title) = object.get("title").and_then(Value::as_str) {
                Detail::Text(title)
            } else if let Some(items) = object.get("paths").and_then(Value::as_array) {
                Detail::Items(items.as_slice(), ", ")
            } else if let Some(prompt) = object.get("prompt").and_then(Value::as_str) {
                Detail::Text(prompt)
            } else {
                Detail::Empty
            };

            match detail {
                Detail::Items(items, sep) if array_has_non_empty_join(items) => {
                    if !action.is_empty() {
                        push_limited(&mut out, &mut left, ": ");
                    }
                    for (i, item) in items.iter().enumerate() {
                        if left == 0 {
                            break;
                        }
                        if i > 0 {
                            push_limited(&mut out, &mut left, sep);
                        }
                        push_plain_limited(&mut out, &mut left, item);
                    }
                }
                Detail::Text(text) if !text.is_empty() => {
                    if !action.is_empty() {
                        push_limited(&mut out, &mut left, ": ");
                    }
                    push_limited(&mut out, &mut left, text);
                }
                _ => {}
            }
            out
        }
        Some(Value::String(text)) => {
            if text.is_ascii() {
                let take = text.len().min(SUMMARY_LIMIT);
                text.get(..take).unwrap_or(text).to_owned()
            } else {
                match text.char_indices().nth(SUMMARY_LIMIT) {
                    Some((idx, _)) => text.get(..idx).unwrap_or(text).to_owned(),
                    None => text.clone(),
                }
            }
        }
        _ => String::new(),
    }
}

/// How a waiting approval ended (`hand-approval-settled.outcome`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HandOutcome {
    Allowed,
    Denied,
    Expired,
}

impl HandOutcome {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "allowed" => Some(Self::Allowed),
            "denied" => Some(Self::Denied),
            "expired" => Some(Self::Expired),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Allowed => "allowed",
            Self::Denied => "denied",
            Self::Expired => "expired",
        }
    }
}

/// One user-socket frame, as the hands read it.
#[derive(Debug, Clone, PartialEq)]
pub enum HandFrame {
    /// Answer with [`SUBSCRIBE`].
    Welcome,
    /// Subscribed (also after a reconnect): read the waiting approvals now.
    Snapshot,
    Pending(HandApproval),
    Settled {
        hand: String,
        id: String,
        outcome: HandOutcome,
    },
    /// Any other frame, or a hand frame whose ids do not check.
    Ignored,
}

macro_rules! ignore_json_others {
    ($default:expr $(, str)?) => {
        fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok($default)
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

/// Lenient string reader: accepts a JSON string and ignores any other JSON value.
struct LenientString(Option<String>);

impl<'de> Deserialize<'de> for LenientString {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientString;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientString(Some(v.to_owned())))
            }
            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientString(Some(v)))
            }
            ignore_json_others!(LenientString(None));
        }
        deserializer.deserialize_any(V)
    }
}

/// Lenient `f64` reader: matches `Value::as_f64` while ignoring any non-number value.
struct LenientF64(Option<f64>);

impl<'de> Deserialize<'de> for LenientF64 {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientF64;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Number::as_f64")]
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v as f64)))
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Number::as_f64")]
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v as f64)))
            }
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(LenientF64(Some(v)))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(LenientF64(None))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientF64(None))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientF64(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HandTag {
    Welcome,
    Snapshot,
    Pending,
    Settled,
    Other,
}

struct LenientTag(HandTag);

impl<'de> Deserialize<'de> for LenientTag {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientTag;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientTag(match v {
                    "welcome" => HandTag::Welcome,
                    "snapshot" => HandTag::Snapshot,
                    "hand-approval-pending" => HandTag::Pending,
                    "hand-approval-settled" => HandTag::Settled,
                    _ => HandTag::Other,
                }))
            }
            ignore_json_others!(LenientTag(HandTag::Other));
        }
        deserializer.deserialize_any(V)
    }
}

struct LenientOutcome(Option<HandOutcome>);

impl<'de> Deserialize<'de> for LenientOutcome {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = LenientOutcome;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientOutcome(HandOutcome::parse(v)))
            }
            ignore_json_others!(LenientOutcome(None));
        }
        deserializer.deserialize_any(V)
    }
}

enum DecodeOutcome {
    Frame(HandFrame),
    DuplicateTag,
}

struct HandFrameSeed {
    now_ms: f64,
}

impl<'de> serde::de::DeserializeSeed<'de> for HandFrameSeed {
    type Value = DecodeOutcome;

    fn deserialize<D: serde::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Self::Value, D::Error> {
        struct Visitor {
            now_ms: f64,
        }

        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = DecodeOutcome;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a hand socket frame object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                use serde::de::IgnoredAny;
                use std::borrow::Cow;

                let mut tag: Option<HandTag> = None;
                let mut duplicate_tag = false;
                let mut hand: Option<String> = None;
                let mut id: Option<String> = None;
                let mut summary: Option<Value> = None;
                let mut at: Option<f64> = None;
                let mut outcome: Option<HandOutcome> = None;

                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    if k.as_ref() == "t" {
                        if tag.is_some() {
                            duplicate_tag = true;
                            let _ = map.next_value::<IgnoredAny>()?;
                        } else {
                            tag = Some(map.next_value::<LenientTag>()?.0);
                        }
                        continue;
                    }
                    if duplicate_tag
                        || matches!(
                            tag,
                            Some(HandTag::Welcome | HandTag::Snapshot | HandTag::Other)
                        )
                    {
                        let _ = map.next_value::<IgnoredAny>()?;
                        continue;
                    }
                    match k.as_ref() {
                        "hand" => hand = map.next_value::<LenientString>()?.0,
                        "id" => id = map.next_value::<LenientString>()?.0,
                        "summary" if tag != Some(HandTag::Settled) => {
                            summary = Some(map.next_value::<Value>()?);
                        }
                        "at" if tag != Some(HandTag::Settled) => {
                            at = map.next_value::<LenientF64>()?.0;
                        }
                        "outcome" if tag != Some(HandTag::Pending) => {
                            outcome = map.next_value::<LenientOutcome>()?.0;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                if duplicate_tag {
                    return Ok(DecodeOutcome::DuplicateTag);
                }
                let frame = match tag {
                    Some(HandTag::Welcome) => HandFrame::Welcome,
                    Some(HandTag::Snapshot) => HandFrame::Snapshot,
                    Some(HandTag::Pending) => match (hand, id) {
                        (Some(hand), Some(id)) if is_hand_id(&hand) && is_approval_id(&id) => {
                            let key = approval_key(&hand, &id);
                            HandFrame::Pending(HandApproval {
                                hand,
                                id,
                                summary: describe(summary.as_ref()),
                                at: at.unwrap_or(self.now_ms),
                                key,
                            })
                        }
                        _ => HandFrame::Ignored,
                    },
                    Some(HandTag::Settled) => match (hand, id, outcome) {
                        (Some(hand), Some(id), Some(outcome))
                            if is_hand_id(&hand) && is_approval_id(&id) =>
                        {
                            HandFrame::Settled { hand, id, outcome }
                        }
                        _ => HandFrame::Ignored,
                    },
                    _ => HandFrame::Ignored,
                };
                Ok(DecodeOutcome::Frame(frame))
            }
        }

        deserializer.deserialize_map(Visitor { now_ms: self.now_ms })
    }
}

impl HandFrame {
    fn decode_from_value(object: &Value, now_ms: f64) -> Self {
        match object.get("t").and_then(Value::as_str) {
            Some("welcome") => Self::Welcome,
            Some("snapshot") => Self::Snapshot,
            Some("hand-approval-pending") => {
                HandApproval::from_value(object, None, now_ms).map_or(Self::Ignored, Self::Pending)
            }
            Some("hand-approval-settled") => {
                let field = |key: &str| object.get(key).and_then(Value::as_str);
                match (field("hand"), field("id"), field("outcome").and_then(HandOutcome::parse)) {
                    (Some(hand), Some(id), Some(outcome))
                        if is_hand_id(hand) && is_approval_id(id) =>
                    {
                        Self::Settled { hand: hand.to_owned(), id: id.to_owned(), outcome }
                    }
                    _ => Self::Ignored,
                }
            }
            _ => Self::Ignored,
        }
    }

    /// Decodes one text frame in a single pass. A snapshot (up to about 1.5 MB)
    /// is only scanned for its type, never built into a value.
    pub fn decode(text: &[u8], now_ms: f64) -> Self {
        use serde::de::DeserializeSeed;
        let mut de = serde_json::Deserializer::from_slice(text);
        match (HandFrameSeed { now_ms }.deserialize(&mut de), de.end()) {
            (Ok(DecodeOutcome::Frame(frame)), Ok(())) => frame,
            (Ok(DecodeOutcome::DuplicateTag), Ok(())) => serde_json::from_slice::<Value>(text)
                .ok()
                .map_or(Self::Ignored, |v| Self::decode_from_value(&v, now_ms)),
            _ => Self::Ignored,
        }
    }
}

/// The user socket's URL on the API origin `api` (`http` gives `ws`, anything else `wss`).
pub fn user_socket_url(api: &str) -> String {
    let api = api.trim_end_matches('/');
    let (scheme, rest) = match api.split_once("://") {
        Some(("http", rest)) => ("ws", rest),
        Some((_, rest)) => ("wss", rest),
        None => ("wss", api),
    };
    let host = rest.split('/').next().unwrap_or(rest);
    format!("{scheme}://{host}{USER_SOCKET_PATH}")
}

/// The delay before reconnect `attempt` (0 first): 500 ms doubling to 30 s,
/// ±20% by `random` in 0..1.
#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "clamped to 0..=36000 ms first, so the cast keeps the value"
)]
pub fn reconnect_delay_ms(attempt: u32, random: f64) -> u64 {
    let base = (500.0 * 2f64.powi(attempt.min(62).try_into().unwrap_or(62))).min(30_000.0);
    let spread = base * 0.2 * (random.clamp(0.0, 1.0) * 2.0 - 1.0);
    (base + spread).clamp(0.0, 36_000.0) as u64
}

/// What a level change names: one hand, or the owner default of new hands of a profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Hand(String),
    Default(HandProfile),
}

impl Target {
    /// A hand id, or `default:<profile>`; none for anything else.
    pub fn parse(text: &str) -> Option<Self> {
        match text.strip_prefix("default:") {
            Some(profile) => HandProfile::parse(profile).map(Self::Default),
            None => is_hand_id(text).then(|| Self::Hand(text.to_owned())),
        }
    }

    /// The text the level proof names.
    pub fn text(&self) -> String {
        match self {
            Self::Hand(hand) => hand.clone(),
            Self::Default(profile) => format!("default:{}", profile.as_str()),
        }
    }

    /// `POST` for a single-use nonce for one raise.
    pub fn challenge_path(&self) -> String {
        match self {
            Self::Hand(hand) => format!("/v1/hands/{hand}/level-challenge"),
            Self::Default(profile) => format!("/v1/hands/defaults/{}/challenge", profile.as_str()),
        }
    }

    /// `PUT {level}` (plus the proof for a raise).
    pub fn level_path(&self) -> String {
        match self {
            Self::Hand(hand) => format!("/v1/hands/{hand}/level"),
            Self::Default(profile) => format!("/v1/hands/defaults/{}", profile.as_str()),
        }
    }
}

/// How a level change goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LevelPlan {
    /// The plain `PUT`; a [`LEVEL_REFUSED`] answer makes it a raise after all
    /// (the known level was stale, or a default's current level is not known).
    Plain,
    /// A raise: challenge, presence proof, then the `PUT`.
    Proof,
}

/// A hand's change from its `known` level: a lower is plain, a raise or an
/// unknown level takes the proof. The app does not know a default's current
/// level, so a default tries the plain `PUT` first.
pub fn level_plan(target: &Target, known: Option<HandLevel>, to: HandLevel) -> LevelPlan {
    match (target, known) {
        (Target::Default(_), _) => LevelPlan::Plain,
        (Target::Hand(_), Some(from)) if !from.is_raise(to) => LevelPlan::Plain,
        (Target::Hand(_), _) => LevelPlan::Proof,
    }
}

/// The texts a person's app signs (backend hand-levels.ts). Each is built
/// here from ids that were checked; the app never signs a text that the
/// server or the wire sent.
pub mod proof {
    use super::{HandLevel, Target};

    /// The install key signs this to register the presence key of `install`.
    pub fn presence_registration(environment: &str, install: &str, x: &str, y: &str) -> String {
        format!("cmux-hand-presence-key:{environment}:{install}:{x}:{y}")
    }

    /// The presence key signs this to raise `target` to `level`.
    pub fn level(environment: &str, target: &Target, level: HandLevel, nonce: &str) -> String {
        format!("cmux-hand-level:{environment}:{}:{}:{nonce}", target.text(), level.as_str())
    }

    /// The install key signs this to allow one waiting request.
    pub fn approval(environment: &str, hand: &str, id: &str) -> String {
        format!("cmux-hand-approval:{environment}:{hand}:{id}:allow")
    }
}

#[cfg(test)]
mod tests;
