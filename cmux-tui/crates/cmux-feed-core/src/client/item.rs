//! One feed item as the owner sends it (plans/cmux-next/feed.md 3.1; the
//! `FeedDO` wire JSON: snake_case, times in Unix ms). Port of Swift
//! `FeedItem` and `FeedWireDecode.item`: the decode is lenient, so one odd
//! item never hides the rest of the feed. The fields the client reads are
//! typed; the kind-specific parts (`prompt`, the answer and cancel records,
//! attachments, actions, context) stay JSON and pass through unchanged, and
//! every member the client does not know (`type`, `answer_schema`, `open`,
//! `mail`, ...) is kept in `extra` and written back as it came.

use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Number, Value};

use super::wire_de::LenientFeedItem;

/// Lifecycle (feed.md 3.6). Answered, cancelled and expired are final.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum State {
    Open,
    Answered,
    Cancelled,
    Expired,
}

impl State {
    pub fn as_str(self) -> &'static str {
        match self {
            State::Open => "open",
            State::Answered => "answered",
            State::Cancelled => "cancelled",
            State::Expired => "expired",
        }
    }

    /// An unknown state reads as open, as the Swift decode does.
    pub fn parse(value: &str) -> Self {
        match value {
            "answered" => State::Answered,
            "cancelled" => State::Cancelled,
            "expired" => State::Expired,
            _ => State::Open,
        }
    }

    pub fn is_closed(self) -> bool {
        self != State::Open
    }
}

/// `low` < `normal` < `high` < `urgent`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Priority {
    Low,
    Normal,
    High,
    Urgent,
}

impl Priority {
    pub fn as_str(self) -> &'static str {
        match self {
            Priority::Low => "low",
            Priority::Normal => "normal",
            Priority::High => "high",
            Priority::Urgent => "urgent",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "low" => Some(Priority::Low),
            "normal" => Some(Priority::Normal),
            "high" => Some(Priority::High),
            "urgent" => Some(Priority::Urgent),
            _ => None,
        }
    }

    /// Higher sorts first.
    pub fn rank(self) -> i8 {
        self as i8
    }

    /// A kind's default priority (feed.md 3.4): notices, reviews and custom
    /// kinds are normal, every other built-in request is high.
    pub fn default_for(kind: &str) -> Self {
        match kind {
            "question" | "choice" | "approve" | "confirm" | "sign-in" | "passkey" | "input"
            | "file" | "handoff" => Priority::High,
            _ => Priority::Normal,
        }
    }
}

/// Who posted the item (feed.md 3.2). `label` and `harness` are what the
/// poster declared; `scope` is its authenticated poster scope.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Poster {
    /// `agent`, `harness`, `app`, `server`, `vm`, `automation`,
    /// `integration`, `system` or `user`; an unknown kind reads as `agent`.
    pub kind: String,
    pub label: String,
    pub harness: Option<String>,
    pub scope: Option<String>,
    /// Members the client does not read, written back unchanged.
    pub extra: Map<String, Value>,
}

#[inline]
pub(super) fn is_poster_kind(kind: &str) -> bool {
    matches!(
        kind,
        "agent"
            | "harness"
            | "app"
            | "server"
            | "vm"
            | "automation"
            | "integration"
            | "system"
            | "user"
    )
}

#[inline]
fn is_poster_known_key(key: &str) -> bool {
    matches!(key, "kind" | "label" | "harness" | "scope")
}

#[inline]
fn is_item_known_key(key: &str) -> bool {
    matches!(
        key,
        "id" | "home"
            | "type"
            | "kind"
            | "title"
            | "body"
            | "prompt"
            | "priority"
            | "dedupe_key"
            | "thread"
            | "context"
            | "attachments"
            | "actions"
            | "expires_at"
            | "poster"
            | "state"
            | "answer"
            | "cancel"
            | "read_at"
            | "seen_at"
            | "archived_at"
            | "snoozed_until"
            | "count"
            | "revision"
            | "created_at"
            | "updated_at"
            | "closed_at"
    )
}

#[inline]
pub(super) fn is_valid_object_row(row: &Value) -> bool {
    row.get("id").is_some_and(Value::is_string)
        && row.get("name").or_else(|| row.get("label")).is_some_and(Value::is_string)
}

#[inline]
pub(super) fn is_valid_record(record: &Value) -> bool {
    record.is_object() && ms(record.get("at")).is_some()
}

#[inline]
pub(super) fn is_valid_cancel(record: &Value) -> bool {
    is_valid_record(record)
        && record.get("reason").and_then(Value::as_str).is_some_and(|reason| {
            matches!(
                reason,
                "poster" | "declined" | "answered_elsewhere" | "superseded" | "poster_gone"
            )
        })
}

impl Poster {
    pub fn new(kind: &str, label: &str) -> Self {
        Self { kind: kind.to_owned(), label: label.to_owned(), ..Self::default() }
    }

    fn from_object(object: &Map<String, Value>) -> Self {
        let mut kind = String::new();
        let mut label = String::new();
        let mut harness = None;
        let mut scope = None;
        let mut extra = Map::new();
        for (k, v) in object {
            match k.as_str() {
                "kind" => {
                    if let Some(s) = v.as_str()
                        && is_poster_kind(s)
                    {
                        kind = s.to_owned();
                    }
                }
                "label" => {
                    if let Some(s) = v.as_str() {
                        label = s.to_owned();
                    }
                }
                "harness" => harness = v.as_str().map(str::to_owned),
                "scope" => scope = v.as_str().map(str::to_owned),
                _ => {
                    extra.insert(k.clone(), v.clone());
                }
            }
        }
        if kind.is_empty() {
            kind = "agent".to_owned();
        }
        Self { kind, label, harness, scope, extra }
    }

    fn from_owned_object(mut extra: Map<String, Value>) -> Self {
        let kind = match extra.remove("kind") {
            Some(Value::String(s)) if is_poster_kind(&s) => s,
            _ => "agent".to_owned(),
        };
        let label = string(extra.remove("label")).unwrap_or_default();
        let harness = string(extra.remove("harness"));
        let scope = string(extra.remove("scope"));
        Self { kind, label, harness, scope, extra }
    }

    fn to_value(&self) -> Value {
        let mut object = self.extra.clone();
        object.insert("kind".to_owned(), Value::String(self.kind.clone()));
        object.insert("label".to_owned(), Value::String(self.label.clone()));
        if let Some(harness) = &self.harness {
            object.insert("harness".to_owned(), Value::String(harness.clone()));
        }
        if let Some(scope) = &self.scope {
            object.insert("scope".to_owned(), Value::String(scope.clone()));
        }
        Value::Object(object)
    }

    /// "Claude Code · api-server", or the label alone.
    pub fn display_label(&self) -> String {
        match self.harness.as_deref().filter(|harness| !harness.is_empty()) {
            None => self.label.clone(),
            Some(harness) if self.label.is_empty() => harness.to_owned(),
            Some(harness) => {
                let mut out = String::with_capacity(
                    harness.len().saturating_add(self.label.len()).saturating_add(4),
                );
                out.push_str(harness);
                out.push_str(" · ");
                out.push_str(&self.label);
                out
            }
        }
    }
}

struct PosterRef<'a>(&'a Poster);

impl Serialize for PosterRef<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let p = self.0;
        let extra_len = p.extra.keys().filter(|k| !is_poster_known_key(k)).count();
        let len = 2usize
            .saturating_add(usize::from(p.harness.is_some()))
            .saturating_add(usize::from(p.scope.is_some()))
            .saturating_add(extra_len);
        let mut map = serializer.serialize_map(Some(len))?;
        if let Some(harness) = &p.harness {
            map.serialize_entry("harness", harness)?;
        }
        map.serialize_entry("kind", &p.kind)?;
        map.serialize_entry("label", &p.label)?;
        if let Some(scope) = &p.scope {
            map.serialize_entry("scope", scope)?;
        }
        for (k, v) in &p.extra {
            if !is_poster_known_key(k) {
                map.serialize_entry(k, v)?;
            }
        }
        map.end()
    }
}

/// One feed item.
#[derive(Clone, Debug, PartialEq)]
pub struct FeedItem {
    /// `fi_` + 20, stable across a home transfer.
    pub id: String,
    /// `cloud` or `local:<install>`.
    pub home: String,
    /// `notice`, or the request's registry kind.
    pub kind: String,
    pub title: String,
    /// Markdown, at most 4096 characters.
    pub body: String,
    /// The kind-specific prompt object (`{}` for a notice).
    pub prompt: Value,
    pub priority: Priority,
    pub dedupe_key: Option<String>,
    pub thread: Option<String>,
    /// `{host, workspace, tab, terminal, browser_tab, acp_session, task, url}`.
    pub context: Map<String, Value>,
    pub attachments: Vec<Value>,
    pub actions: Vec<Value>,
    pub expires_at: Option<i64>,
    pub poster: Poster,
    pub state: State,
    /// `{value, by, device, at}`.
    pub answer: Option<Value>,
    /// `{reason, by, at, note?}`.
    pub cancel: Option<Value>,
    pub read_at: Option<i64>,
    pub seen_at: Option<i64>,
    pub archived_at: Option<i64>,
    pub snoozed_until: Option<i64>,
    /// How many posts the dedupe key coalesced.
    pub count: i64,
    pub revision: i64,
    pub created_at: i64,
    pub updated_at: i64,
    pub closed_at: Option<i64>,
    /// Members the client does not read, written back unchanged.
    pub extra: Map<String, Value>,
}

/// A JSON number as Unix ms (fractions round down, as the Swift `Date` did
/// not keep them either once shown).
pub(crate) fn ms(value: Option<&Value>) -> Option<i64> {
    let value = value?;
    value.as_i64().or_else(|| value.as_f64().and_then(whole_ms))
}

#[inline]
fn string(value: Option<Value>) -> Option<String> {
    match value {
        Some(Value::String(text)) => Some(text),
        _ => None,
    }
}

fn opt(value: Option<i64>) -> Value {
    value.map_or(Value::Null, |n| Value::Number(Number::from(n)))
}

impl FeedItem {
    /// A notice with the owner's defaults (tests, integration posts).
    pub fn notice(id: &str, title: &str, poster: Poster, created_at: i64) -> Self {
        Self {
            id: id.to_owned(),
            home: "cloud".to_owned(),
            kind: "notice".to_owned(),
            title: title.to_owned(),
            body: String::new(),
            prompt: Value::Object(Map::new()),
            priority: Priority::Normal,
            dedupe_key: None,
            thread: None,
            context: Map::new(),
            attachments: Vec::new(),
            actions: Vec::new(),
            expires_at: None,
            poster,
            state: State::Open,
            answer: None,
            cancel: None,
            read_at: None,
            seen_at: None,
            archived_at: None,
            snoozed_until: None,
            count: 1,
            revision: 1,
            created_at,
            updated_at: created_at,
            closed_at: None,
            extra: Map::new(),
        }
    }

    /// The item of the owner's JSON, or `None` without an `id`, a `title`,
    /// a `poster` object or a numeric `created_at` (Swift
    /// `FeedWireDecode.item`). Every other part falls back to its default.
    pub fn from_value(value: &Value) -> Option<Self> {
        let object = value.as_object()?;
        let id = object.get("id")?.as_str()?.to_owned();
        let title = object.get("title")?.as_str()?.to_owned();
        let poster = Poster::from_object(object.get("poster")?.as_object()?);
        let created_at = ms(object.get("created_at"))?;
        let kind = object
            .get("kind")
            .and_then(Value::as_str)
            .map_or_else(|| "notice".to_owned(), str::to_owned);
        let prompt = match object.get("prompt") {
            Some(Value::Object(prompt)) => Value::Object(prompt.clone()),
            _ => Value::Object(Map::new()),
        };
        let priority = object
            .get("priority")
            .and_then(Value::as_str)
            .and_then(Priority::parse)
            .unwrap_or_else(|| Priority::default_for(&kind));
        let filter_rows = |value: Option<&Value>| match value {
            Some(Value::Array(rows)) => {
                rows.iter().filter(|row| is_valid_object_row(row)).cloned().collect()
            }
            _ => Vec::new(),
        };
        let attachments = filter_rows(object.get("attachments"));
        let actions = filter_rows(object.get("actions"));
        let context = object.get("context").and_then(Value::as_object).cloned().unwrap_or_default();
        let answer = object.get("answer").filter(|r| is_valid_record(r)).cloned();
        let cancel = object.get("cancel").filter(|r| is_valid_cancel(r)).cloned();
        let updated_at = ms(object.get("updated_at")).unwrap_or(created_at);
        let mut extra = Map::new();
        for (k, v) in object {
            if !is_item_known_key(k) {
                extra.insert(k.clone(), v.clone());
            }
        }
        Some(Self {
            id,
            home: object
                .get("home")
                .and_then(Value::as_str)
                .map_or_else(|| "cloud".to_owned(), str::to_owned),
            title,
            body: object.get("body").and_then(Value::as_str).map(str::to_owned).unwrap_or_default(),
            prompt,
            priority,
            dedupe_key: object.get("dedupe_key").and_then(Value::as_str).map(str::to_owned),
            thread: object.get("thread").and_then(Value::as_str).map(str::to_owned),
            context,
            attachments,
            actions,
            expires_at: ms(object.get("expires_at")),
            poster,
            state: object.get("state").and_then(Value::as_str).map_or(State::Open, State::parse),
            answer,
            cancel,
            read_at: ms(object.get("read_at")),
            seen_at: ms(object.get("seen_at")),
            archived_at: ms(object.get("archived_at")),
            snoozed_until: ms(object.get("snoozed_until")),
            count: object.get("count").and_then(Value::as_i64).unwrap_or(1),
            revision: object.get("revision").and_then(Value::as_i64).unwrap_or(1),
            created_at,
            updated_at,
            closed_at: ms(object.get("closed_at")),
            kind,
            extra,
        })
    }

    /// Consumes an owned JSON value without cloning its maps or strings.
    pub(crate) fn from_owned_value(value: Value) -> Option<Self> {
        let Value::Object(mut object) = value else {
            return None;
        };
        let mut take = |key: &str| object.remove(key);
        let id = string(take("id"))?;
        let title = string(take("title"))?;
        let poster = match take("poster") {
            Some(Value::Object(poster)) => Poster::from_owned_object(poster),
            _ => return None,
        };
        let created_at = ms(take("created_at").as_ref())?;
        let kind = string(take("kind")).unwrap_or_else(|| "notice".to_owned());
        let prompt = match take("prompt") {
            Some(Value::Object(prompt)) => Value::Object(prompt),
            _ => Value::Object(Map::new()),
        };
        let priority = string(take("priority"))
            .and_then(|p| Priority::parse(&p))
            .unwrap_or_else(|| Priority::default_for(&kind));
        let objects = |value: Option<Value>| match value {
            Some(Value::Array(rows)) => rows.into_iter().filter(is_valid_object_row).collect(),
            _ => Vec::new(),
        };
        let attachments = objects(take("attachments"));
        let actions = objects(take("actions"));
        let context = match take("context") {
            Some(Value::Object(context)) => context,
            _ => Map::new(),
        };
        let answer = take("answer").filter(is_valid_record);
        let cancel = take("cancel").filter(is_valid_cancel);
        let updated_at = ms(take("updated_at").as_ref()).unwrap_or(created_at);
        let home = string(take("home")).unwrap_or_else(|| "cloud".to_owned());
        let body = string(take("body")).unwrap_or_default();
        let dedupe_key = string(take("dedupe_key"));
        let thread = string(take("thread"));
        let expires_at = ms(take("expires_at").as_ref());
        let state = string(take("state")).map_or(State::Open, |s| State::parse(&s));
        let read_at = ms(take("read_at").as_ref());
        let seen_at = ms(take("seen_at").as_ref());
        let archived_at = ms(take("archived_at").as_ref());
        let snoozed_until = ms(take("snoozed_until").as_ref());
        let count = take("count").and_then(|v| v.as_i64()).unwrap_or(1);
        let revision = take("revision").and_then(|v| v.as_i64()).unwrap_or(1);
        let closed_at = ms(take("closed_at").as_ref());
        // `type` is derived from the kind on the way out.
        object.remove("type");
        Some(Self {
            id,
            home,
            kind,
            title,
            body,
            prompt,
            priority,
            dedupe_key,
            thread,
            context,
            attachments,
            actions,
            expires_at,
            poster,
            state,
            answer,
            cancel,
            read_at,
            seen_at,
            archived_at,
            snoozed_until,
            count,
            revision,
            created_at,
            updated_at,
            closed_at,
            extra: object,
        })
    }

    /// The owner's JSON: every member, absent optional ones as `null`.
    pub fn to_value(&self) -> Value {
        let mut object = self.extra.clone();
        let mut put = |key: &str, value: Value| {
            object.insert(key.to_owned(), value);
        };
        put("id", Value::String(self.id.clone()));
        put("home", Value::String(self.home.clone()));
        put("type", Value::String(if self.is_request() { "request" } else { "notice" }.to_owned()));
        put("kind", Value::String(self.kind.clone()));
        put("title", Value::String(self.title.clone()));
        put("body", Value::String(self.body.clone()));
        put("prompt", self.prompt.clone());
        put("priority", Value::String(self.priority.as_str().to_owned()));
        put(
            "dedupe_key",
            self.dedupe_key.as_ref().map_or(Value::Null, |key| Value::String(key.clone())),
        );
        put(
            "thread",
            self.thread.as_ref().map_or(Value::Null, |thread| Value::String(thread.clone())),
        );
        put("context", Value::Object(self.context.clone()));
        put("attachments", Value::Array(self.attachments.clone()));
        put("actions", Value::Array(self.actions.clone()));
        put("expires_at", opt(self.expires_at));
        put("poster", self.poster.to_value());
        put("state", Value::String(self.state.as_str().to_owned()));
        put("answer", self.answer.clone().unwrap_or(Value::Null));
        put("cancel", self.cancel.clone().unwrap_or(Value::Null));
        put("read_at", opt(self.read_at));
        put("seen_at", opt(self.seen_at));
        put("archived_at", opt(self.archived_at));
        put("snoozed_until", opt(self.snoozed_until));
        put("count", Value::Number(Number::from(self.count)));
        put("revision", Value::Number(Number::from(self.revision)));
        put("created_at", Value::Number(Number::from(self.created_at)));
        put("updated_at", Value::Number(Number::from(self.updated_at)));
        put("closed_at", opt(self.closed_at));
        Value::Object(object)
    }

    pub fn is_request(&self) -> bool {
        self.kind != "notice"
    }

    /// A request still waiting for its answer.
    pub fn is_open_request(&self) -> bool {
        self.is_request() && self.state == State::Open
    }

    pub fn is_unread(&self) -> bool {
        self.read_at.is_none()
    }

    pub fn is_archived(&self) -> bool {
        self.archived_at.is_some()
    }

    /// Snoozed until a moment after `now`: out of the active lists.
    pub fn is_snoozed(&self, now: i64) -> bool {
        self.snoozed_until.is_some_and(|until| until > now)
    }

    /// In the active lists: not archived, not snoozed.
    pub fn is_active(&self, now: i64) -> bool {
        !self.is_archived() && !self.is_snoozed(now)
    }

    /// Items of a local owner carry a "this Mac only" badge.
    pub fn is_local(&self) -> bool {
        self.home.starts_with("local:")
    }

    /// A string member of the context (`url`, `tab`, `terminal`, ...).
    pub fn context_str(&self, key: &str) -> Option<&str> {
        self.context.get(key).and_then(Value::as_str)
    }
}

impl Serialize for FeedItem {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let extra_len = self.extra.keys().filter(|k| !is_item_known_key(k)).count();
        let len = 27usize.saturating_add(extra_len);
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("actions", &self.actions)?;
        map.serialize_entry("answer", &self.answer)?;
        map.serialize_entry("archived_at", &self.archived_at)?;
        map.serialize_entry("attachments", &self.attachments)?;
        map.serialize_entry("body", &self.body)?;
        map.serialize_entry("cancel", &self.cancel)?;
        map.serialize_entry("closed_at", &self.closed_at)?;
        map.serialize_entry("context", &self.context)?;
        map.serialize_entry("count", &self.count)?;
        map.serialize_entry("created_at", &self.created_at)?;
        map.serialize_entry("dedupe_key", &self.dedupe_key)?;
        map.serialize_entry("expires_at", &self.expires_at)?;
        map.serialize_entry("home", &self.home)?;
        map.serialize_entry("id", &self.id)?;
        map.serialize_entry("kind", &self.kind)?;
        map.serialize_entry("poster", &PosterRef(&self.poster))?;
        map.serialize_entry("priority", self.priority.as_str())?;
        map.serialize_entry("prompt", &self.prompt)?;
        map.serialize_entry("read_at", &self.read_at)?;
        map.serialize_entry("revision", &self.revision)?;
        map.serialize_entry("seen_at", &self.seen_at)?;
        map.serialize_entry("snoozed_until", &self.snoozed_until)?;
        map.serialize_entry("state", self.state.as_str())?;
        map.serialize_entry("thread", &self.thread)?;
        map.serialize_entry("title", &self.title)?;
        map.serialize_entry("type", if self.is_request() { "request" } else { "notice" })?;
        map.serialize_entry("updated_at", &self.updated_at)?;
        for (k, v) in &self.extra {
            if !is_item_known_key(k) {
                map.serialize_entry(k, v)?;
            }
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for FeedItem {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        LenientFeedItem::deserialize(deserializer)?.0.ok_or_else(|| {
            serde::de::Error::custom(
                "a feed item needs an id, a title, a poster object and a numeric created_at",
            )
        })
    }
}

/// A finite JSON number of milliseconds, rounded down, when it fits an `i64`.
pub(crate) fn whole_ms(value: f64) -> Option<i64> {
    let floor = value.floor();
    // i64::MIN is exactly representable; i64::MAX is not, so the upper bound is exclusive.
    (-9_223_372_036_854_775_808.0..9_223_372_036_854_775_808.0).contains(&floor).then(|| {
        #[allow(
            clippy::cast_possible_truncation,
            reason = "checked above: finite, whole and inside i64's range"
        )]
        let whole = floor as i64;
        whole
    })
}

#[cfg(test)]
mod serialize_len_tests {
    use super::*;
    use serde::ser::Serialize as _;

    #[test]
    fn serialize_map_length_excludes_colliding_known_extra_keys() {
        let mut poster = Poster::new("agent", "bot");
        poster.extra.insert("kind".to_owned(), Value::String("shadow".to_owned()));
        poster.extra.insert("custom_p".to_owned(), Value::Bool(true));

        let mut item = FeedItem::notice("fi_1", "Hello", poster, 1_700_000_000_000);
        item.extra.insert("id".to_owned(), Value::String("shadow".to_owned()));
        item.extra.insert("custom_i".to_owned(), Value::from(42));

        let val = serde_json::to_value(&item).expect("to_value");
        let obj = val.as_object().expect("object");
        assert_eq!(obj.get("id").and_then(Value::as_str), Some("fi_1"));
        assert_eq!(obj.get("custom_i").and_then(Value::as_i64), Some(42));
        assert_eq!(obj.len(), 28);
        let pobj = obj.get("poster").and_then(Value::as_object).expect("poster");
        assert_eq!(pobj.get("kind").and_then(Value::as_str), Some("agent"));
        assert_eq!(pobj.get("custom_p").and_then(Value::as_bool), Some(true));
        assert_eq!(pobj.len(), 3);
        let _ = item.serialize(serde_json::value::Serializer).expect("serialize");
    }
}
