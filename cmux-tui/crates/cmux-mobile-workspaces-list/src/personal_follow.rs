//! A phone's copy of one Mac's `list-personal` reply, kept current by the change sets the Mac's
//! daemon sends on `personal-changed` (`personal-deltas-v1`, workspaces and pins) instead of a
//! whole `list-personal` after every change. The engine is the Mac's own
//! (`cmux_layout_reducer::{personal_rows, personal_pins}`); this module decides when the phone may
//! trust it.
//!
//! Before, a Mac adding 100 workspaces sent 100 `personal-changed` events and the phone read
//! `list-personal` (65 to 73 KB each) after each one (3.48 MB, 2026-12-14). With this follower,
//! the phone reads `list-personal` once on connect and applies each change set in place; the reply
//! it hands to the Swift decoder is the same shape `list-personal` would have sent.
//!
//! The rule is that the phone never draws from a reply that could differ from the Mac's:
//!
//! - [`PersonalFollow::load`] takes a `list-personal` reply only when every workspace row has its
//!   key and its place as its `index`, so a change set applies cleanly.
//! - [`PersonalFollow::apply`] takes a `personal-changed` event only when it follows the revision
//!   held, carries no part this build does not know, and its change sets produce the count and
//!   order the Mac sent. Anything else is [`Step::Reread`]: the phone reads `list-personal` whole.
//! - A reconnect drops the follower: the daemon on the other end may be another registry, with
//!   revisions of its own) reads `list-personal` first and makes a new follower.

use crate::plan::FxHashSet;
use cmux_layout_reducer::{personal_pins, personal_rows};
use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, Visitor};
#[cfg(test)]
use serde_json::json;
use serde_json::{Number, Value};
use std::borrow::Cow;
use std::fmt;

/// What an event did to the reply held.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// The change set is in: the reply now, as `list-personal` would answer it.
    Applied(Vec<u8>),
    /// Nothing to do: the event is at or below the revision held.
    Held,
    /// The reply held may not be the Mac's: read `list-personal` and [`PersonalFollow::load`] it.
    Reread,
}

/// One Mac's `list-personal` reply, followed by its change sets.
#[derive(Debug)]
pub struct PersonalFollow {
    /// The reply as read (`{"ok":true,"data":{...}}`, or the bare data).
    reply: Value,
    /// Whether the personal state is under `data`.
    wrapped: bool,
    revision: u64,
}

struct ParsedEvent {
    is_personal_changed: bool,
    personal_revision: Option<u64>,
    previous_revision: Option<u64>,
    has_unknown_key: bool,
    workspaces: Option<Value>,
    pins: Option<Value>,
}

/// `DeserializeSeed` that parses a `personal-changed` event without allocating a `Map<String, Value>`
/// for the outer object, and skips `workspaces`/`pins` payloads via `IgnoredAny` as soon as the
/// event is known to be `Held` or `Reread`.
struct PersonalEventSeed {
    held_revision: u64,
}

impl<'de> DeserializeSeed<'de> for PersonalEventSeed {
    type Value = ParsedEvent;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_map(self)
    }
}

struct OptU64;

impl<'de> DeserializeSeed<'de> for OptU64 {
    type Value = Option<u64>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for OptU64 {
    type Value = Option<u64>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }

    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
        Ok(Some(v))
    }

    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
        Ok(u64::try_from(v).ok())
    }

    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(None)
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(None)
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(None)
    }
}

struct IsEventTag;

impl<'de> DeserializeSeed<'de> for IsEventTag {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for IsEventTag {
    type Value = bool;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }

    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(v == "personal-changed")
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(false)
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(false)
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(false)
    }
}

impl<'de> Visitor<'de> for PersonalEventSeed {
    type Value = ParsedEvent;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut is_personal_changed = false;
        let mut saw_bad_event = false;
        let mut personal_revision: Option<u64> = None;
        let mut saw_bad_personal_rev = false;
        let mut previous_revision: Option<u64> = None;
        let mut saw_bad_prev_rev = false;
        let mut has_unknown_key = false;
        let mut workspaces: Option<Value> = None;
        let mut pins: Option<Value> = None;

        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            let skip_payload = saw_bad_event
                || saw_bad_personal_rev
                || saw_bad_prev_rev
                || has_unknown_key
                || personal_revision.is_some_and(|r| r <= self.held_revision);
            match key.as_ref() {
                "event" => {
                    let ok = map.next_value_seed(IsEventTag)?;
                    is_personal_changed = ok;
                    saw_bad_event = !ok;
                }
                "personal_revision" => {
                    let rev = map.next_value_seed(OptU64)?;
                    personal_revision = rev;
                    saw_bad_personal_rev = rev.is_none();
                }
                "previous_revision" => {
                    let prev = map.next_value_seed(OptU64)?;
                    previous_revision = prev;
                    saw_bad_prev_rev = prev != Some(self.held_revision);
                }
                "workspaces" => {
                    if skip_payload {
                        let _ = map.next_value::<IgnoredAny>()?;
                        workspaces = None;
                    } else {
                        workspaces = Some(map.next_value::<Value>()?);
                    }
                }
                "pins" => {
                    if skip_payload {
                        let _ = map.next_value::<IgnoredAny>()?;
                        pins = None;
                    } else {
                        pins = Some(map.next_value::<Value>()?);
                    }
                }
                _ => {
                    has_unknown_key = true;
                    let _ = map.next_value::<IgnoredAny>()?;
                }
            }
        }

        Ok(ParsedEvent {
            is_personal_changed,
            personal_revision,
            previous_revision,
            has_unknown_key,
            workspaces,
            pins,
        })
    }
}

impl PersonalFollow {
    /// The follower of `reply` (a whole `list-personal` reply), or `None` when its rows are not
    /// ones a change set applies to.
    pub fn load(reply: &[u8]) -> Option<Self> {
        let reply: Value = serde_json::from_slice(reply).ok()?;
        if reply.get("ok") == Some(&Value::Bool(false)) {
            return None;
        }
        let wrapped = reply.get("data").is_some_and(Value::is_object);
        let data = if wrapped { reply.get("data")? } else { &reply };
        let revision = data.get("personal_revision")?.as_u64()?;
        let rows = data.get("workspaces")?.as_array()?;
        // Single-pass verification equivalent to `personal_rows::changes(rows, rows)` +
        // `personal_rows::apply(rows, &nothing) == Some(rows)`: every row is an object with
        // sequential unsigned `index` and unique string `(session_id, workspace_key)`.
        let mut seen: FxHashSet<(&str, &str)> =
            FxHashSet::with_capacity_and_hasher(rows.len(), Default::default());
        for (index, row) in rows.iter().enumerate() {
            let obj = row.as_object()?;
            if obj.get("index").and_then(Value::as_u64) != u64::try_from(index).ok() {
                return None;
            }
            let session = obj.get("session_id")?.as_str()?;
            let workspace = obj.get("workspace_key")?.as_str()?;
            if !seen.insert((session, workspace)) {
                return None;
            }
        }
        Some(Self { reply, wrapped, revision })
    }

    /// The `personal_revision` of the reply held.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The reply held, as `list-personal` would answer it.
    pub fn reply(&self) -> Vec<u8> {
        serde_json::to_vec(&self.reply).unwrap_or_default()
    }

    /// Takes one `personal-changed` event.
    pub fn apply(&mut self, event: &[u8]) -> Step {
        let mut de = serde_json::Deserializer::from_slice(event);
        let Ok(parsed) = (PersonalEventSeed { held_revision: self.revision }).deserialize(&mut de)
        else {
            return Step::Reread;
        };
        if de.end().is_err() {
            return Step::Reread;
        }
        if !parsed.is_personal_changed {
            return Step::Reread;
        }
        let Some(revision) = parsed.personal_revision else {
            return Step::Reread;
        };
        if revision <= self.revision {
            return Step::Held;
        }
        // A part a newer Mac added (another table's changes) is not skipped.
        if parsed.has_unknown_key {
            return Step::Reread;
        }
        if parsed.previous_revision != Some(self.revision) {
            return Step::Reread;
        }
        let Some(changes) = parsed.workspaces.as_ref() else { return Step::Reread };
        let data = if self.wrapped { self.reply.get_mut("data") } else { Some(&mut self.reply) };
        let Some(data) = data.and_then(Value::as_object_mut) else { return Step::Reread };
        let Some(rows) = data.get("workspaces").and_then(Value::as_array) else {
            return Step::Reread;
        };
        let Some(next) = personal_rows::apply(rows, changes) else { return Step::Reread };
        // The pins' change set comes with the rows' (a workspace the Mac app adds is pinned to
        // its window's room first): both go in, or neither does.
        let pins = match parsed.pins.as_ref() {
            None => None,
            Some(changes) => {
                let held = data.get("pins").and_then(Value::as_array);
                let Some(next) = held.and_then(|held| personal_pins::apply(held, changes)) else {
                    return Step::Reread;
                };
                Some(next)
            }
        };
        if let Some(slot) = data.get_mut("workspaces") {
            *slot = Value::Array(next);
        } else {
            data.insert("workspaces".to_string(), Value::Array(next));
        }
        if let Some(pins) = pins {
            if let Some(slot) = data.get_mut("pins") {
                *slot = Value::Array(pins);
            } else {
                data.insert("pins".to_string(), Value::Array(pins));
            }
        }
        if let Some(slot) = data.get_mut("personal_revision") {
            *slot = Value::Number(Number::from(revision));
        } else {
            data.insert("personal_revision".to_string(), Value::Number(Number::from(revision)));
        }
        self.revision = revision;
        Step::Applied(self.reply())
    }
}

#[cfg(test)]
#[path = "personal_follow_tests.rs"]
mod tests;
