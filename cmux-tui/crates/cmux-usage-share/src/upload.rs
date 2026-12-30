//! The uploader: reads the spool past a per-file byte cursor, sends batches of at most
//! [`MAX_RECORDS`] records and [`MAX_BODY_BYTES`] to cmux-platform, and moves the cursor only past
//! a batch the server accepted. The server keys a record by person, install, at, src and the hash
//! of its event, so a batch sent again after a lost answer counts once.

use crate::ids::tmp_path;
use crate::record::{Outcome, Record};
use serde::de::{self, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;
use std::future::Future;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

/// Records per upload (cmux-platform's `USAGE_MAX_RECORDS`).
pub const MAX_RECORDS: usize = 5000;
/// The largest upload body (cmux-platform's `USAGE_MAX_BODY_BYTES`).
pub const MAX_BODY_BYTES: usize = 1024 * 1024;
/// The cursor file: spool file name -> bytes already sent.
pub const CURSOR_FILE: &str = "cursor.json";

pub type Cursor = BTreeMap<String, u64>;

/// The cursor in `dir`; empty when missing or unreadable.
pub fn read_cursor(dir: &Path) -> Cursor {
    std::fs::read(dir.join(CURSOR_FILE))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

/// Writes the cursor atomically (a 0600 temp file renamed over it), keeping only files that exist.
pub fn write_cursor(dir: &Path, cursor: &Cursor) -> std::io::Result<()> {
    let present = crate::spool::files(dir);
    let kept: BTreeMap<&str, u64> = cursor
        .iter()
        .filter(|(k, _)| present.binary_search(k).is_ok())
        .map(|(k, v)| (k.as_str(), *v))
        .collect();
    let path = dir.join(CURSOR_FILE);
    let tmp = tmp_path(&path);
    {
        let mut file = crate::spool::open_private(&tmp, false)?;
        let mut buf = Vec::with_capacity(kept.len().saturating_mul(32).max(2));
        serde_json::to_writer(&mut buf, &kept).map_err(std::io::Error::other)?;
        file.write_all(&buf)?;
        file.sync_all()?;
    }
    std::fs::rename(&tmp, &path)
}

/// One upload body and where the cursor goes once it is accepted.
#[derive(Debug, Clone, PartialEq)]
pub struct Batch {
    pub body: Vec<u8>,
    pub records: usize,
    /// The cursor after this batch.
    pub cursor: Cursor,
}

const HEAD_A: &[u8] = b"{\"install\":\"";
const HEAD_B: &[u8] = b"\",\"records\":[";
const TAIL: &[u8] = b"]}";

/// Zero-copy mirror of [`Record`] for fast canonical re-serialization without per-field `String`
/// allocations, `serde` internal-tag buffering, or `FlatMapSerializer` overhead.
#[derive(Deserialize)]
struct RecordRef<'a> {
    at: u64,
    #[serde(borrow)]
    src: Cow<'a, str>,
    #[serde(borrow)]
    ev: EventRef<'a>,
}

enum EventRef<'a> {
    Session(SessionEventRef<'a>),
    Turn(TurnEventRef<'a>),
}

struct SessionEventRef<'a> {
    session: Cow<'a, str>,
    harness: Cow<'a, str>,
    machine: Cow<'a, str>,
}

struct TurnEventRef<'a> {
    session: Cow<'a, str>,
    harness: Cow<'a, str>,
    model: Option<Cow<'a, str>>,
    ms: u64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    tool_calls: u32,
    subagents: u32,
    repo: Option<Cow<'a, str>>,
    machine: Option<Cow<'a, str>>,
    cost_usd: Option<f64>,
    outcome: Option<Outcome>,
}

#[derive(Deserialize)]
#[serde(field_identifier, rename_all = "snake_case")]
enum SessionField {
    Session,
    Harness,
    Machine,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(field_identifier, rename_all = "snake_case")]
enum TurnField {
    Session,
    Harness,
    Model,
    Ms,
    InputTokens,
    OutputTokens,
    CacheReadTokens,
    CacheWriteTokens,
    ToolCalls,
    Subagents,
    Repo,
    Machine,
    CostUsd,
    Outcome,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(field_identifier)]
enum FirstKey {
    #[serde(rename = "t")]
    Tag,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum EventTag {
    Session,
    Turn,
}

impl<'de: 'a, 'a> Deserialize<'de> for EventRef<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EventVisitor;
        impl<'de> Visitor<'de> for EventVisitor {
            type Value = EventRef<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tagged usage event object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let Some(FirstKey::Tag) = map.next_key::<FirstKey>()? else {
                    return Err(de::Error::custom("deferred_tag_order"));
                };
                match map.next_value::<EventTag>()? {
                    EventTag::Session => {
                        let mut session = None;
                        let mut harness = None;
                        let mut machine = None;
                        while let Some(key) = map.next_key::<SessionField>()? {
                            match key {
                                SessionField::Session => {
                                    if session.is_some() {
                                        return Err(de::Error::duplicate_field("session"));
                                    }
                                    session = Some(map.next_value::<Cow<'de, str>>()?);
                                }
                                SessionField::Harness => {
                                    if harness.is_some() {
                                        return Err(de::Error::duplicate_field("harness"));
                                    }
                                    harness = Some(map.next_value::<Cow<'de, str>>()?);
                                }
                                SessionField::Machine => {
                                    if machine.is_some() {
                                        return Err(de::Error::duplicate_field("machine"));
                                    }
                                    machine = Some(map.next_value::<Cow<'de, str>>()?);
                                }
                                SessionField::Other => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        Ok(EventRef::Session(SessionEventRef {
                            session: session.ok_or_else(|| de::Error::missing_field("session"))?,
                            harness: harness.ok_or_else(|| de::Error::missing_field("harness"))?,
                            machine: machine.ok_or_else(|| de::Error::missing_field("machine"))?,
                        }))
                    }
                    EventTag::Turn => {
                        let mut session = None;
                        let mut harness = None;
                        let mut model = None;
                        let mut ms = None;
                        let mut input_tokens = None;
                        let mut output_tokens = None;
                        let mut cache_read_tokens = None;
                        let mut cache_write_tokens = None;
                        let mut tool_calls = None;
                        let mut subagents = None;
                        let mut repo = None;
                        let mut machine = None;
                        let mut cost_usd = None;
                        let mut outcome = None;
                        while let Some(key) = map.next_key::<TurnField>()? {
                            match key {
                                TurnField::Session => {
                                    if session.is_some() {
                                        return Err(de::Error::duplicate_field("session"));
                                    }
                                    session = Some(map.next_value::<Cow<'de, str>>()?);
                                }
                                TurnField::Harness => {
                                    if harness.is_some() {
                                        return Err(de::Error::duplicate_field("harness"));
                                    }
                                    harness = Some(map.next_value::<Cow<'de, str>>()?);
                                }
                                TurnField::Model => {
                                    if model.is_some() {
                                        return Err(de::Error::duplicate_field("model"));
                                    }
                                    model = Some(map.next_value::<Option<Cow<'de, str>>>()?);
                                }
                                TurnField::Ms => {
                                    if ms.is_some() {
                                        return Err(de::Error::duplicate_field("ms"));
                                    }
                                    ms = Some(map.next_value::<u64>()?);
                                }
                                TurnField::InputTokens => {
                                    if input_tokens.is_some() {
                                        return Err(de::Error::duplicate_field("input_tokens"));
                                    }
                                    input_tokens = Some(map.next_value::<u64>()?);
                                }
                                TurnField::OutputTokens => {
                                    if output_tokens.is_some() {
                                        return Err(de::Error::duplicate_field("output_tokens"));
                                    }
                                    output_tokens = Some(map.next_value::<u64>()?);
                                }
                                TurnField::CacheReadTokens => {
                                    if cache_read_tokens.is_some() {
                                        return Err(de::Error::duplicate_field(
                                            "cache_read_tokens",
                                        ));
                                    }
                                    cache_read_tokens = Some(map.next_value::<u64>()?);
                                }
                                TurnField::CacheWriteTokens => {
                                    if cache_write_tokens.is_some() {
                                        return Err(de::Error::duplicate_field(
                                            "cache_write_tokens",
                                        ));
                                    }
                                    cache_write_tokens = Some(map.next_value::<u64>()?);
                                }
                                TurnField::ToolCalls => {
                                    if tool_calls.is_some() {
                                        return Err(de::Error::duplicate_field("tool_calls"));
                                    }
                                    tool_calls = Some(map.next_value::<u32>()?);
                                }
                                TurnField::Subagents => {
                                    if subagents.is_some() {
                                        return Err(de::Error::duplicate_field("subagents"));
                                    }
                                    subagents = Some(map.next_value::<u32>()?);
                                }
                                TurnField::Repo => {
                                    if repo.is_some() {
                                        return Err(de::Error::duplicate_field("repo"));
                                    }
                                    repo = Some(map.next_value::<Option<Cow<'de, str>>>()?);
                                }
                                TurnField::Machine => {
                                    if machine.is_some() {
                                        return Err(de::Error::duplicate_field("machine"));
                                    }
                                    machine = Some(map.next_value::<Option<Cow<'de, str>>>()?);
                                }
                                TurnField::CostUsd => {
                                    if cost_usd.is_some() {
                                        return Err(de::Error::duplicate_field("cost_usd"));
                                    }
                                    cost_usd = Some(map.next_value::<Option<f64>>()?);
                                }
                                TurnField::Outcome => {
                                    if outcome.is_some() {
                                        return Err(de::Error::duplicate_field("outcome"));
                                    }
                                    outcome = Some(map.next_value::<Option<Outcome>>()?);
                                }
                                TurnField::Other => {
                                    let _ = map.next_value::<IgnoredAny>()?;
                                }
                            }
                        }
                        Ok(EventRef::Turn(TurnEventRef {
                            session: session.ok_or_else(|| de::Error::missing_field("session"))?,
                            harness: harness.ok_or_else(|| de::Error::missing_field("harness"))?,
                            model: model.flatten(),
                            ms: ms.ok_or_else(|| de::Error::missing_field("ms"))?,
                            input_tokens: input_tokens
                                .ok_or_else(|| de::Error::missing_field("input_tokens"))?,
                            output_tokens: output_tokens
                                .ok_or_else(|| de::Error::missing_field("output_tokens"))?,
                            cache_read_tokens: cache_read_tokens
                                .ok_or_else(|| de::Error::missing_field("cache_read_tokens"))?,
                            cache_write_tokens: cache_write_tokens
                                .ok_or_else(|| de::Error::missing_field("cache_write_tokens"))?,
                            tool_calls: tool_calls
                                .ok_or_else(|| de::Error::missing_field("tool_calls"))?,
                            subagents: subagents
                                .ok_or_else(|| de::Error::missing_field("subagents"))?,
                            repo: repo.flatten(),
                            machine: machine.flatten(),
                            cost_usd: cost_usd.flatten(),
                            outcome: outcome.flatten(),
                        }))
                    }
                }
            }
        }
        deserializer.deserialize_map(EventVisitor)
    }
}

#[inline]
fn push_u64_decimal(out: &mut Vec<u8>, mut value: u64) {
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(value % 10).unwrap_or(0));
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Some(digits) = buf.get(pos..) {
        out.extend_from_slice(digits);
    }
}

#[inline]
fn push_json_str(out: &mut Vec<u8>, s: &str) -> bool {
    if !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
        out.push(b'"');
        out.extend_from_slice(s.as_bytes());
        out.push(b'"');
        true
    } else {
        serde_json::to_writer(out, s).is_ok()
    }
}

fn write_record_ref(record: &RecordRef<'_>, out: &mut Vec<u8>) -> bool {
    out.extend_from_slice(br#"{"at":"#);
    push_u64_decimal(out, record.at);
    out.extend_from_slice(br#","src":"#);
    if !push_json_str(out, &record.src) {
        return false;
    }
    out.extend_from_slice(br#","ev":{"#);
    match &record.ev {
        EventRef::Session(s) => {
            out.extend_from_slice(br#""t":"session","session":"#);
            if !push_json_str(out, &s.session) {
                return false;
            }
            out.extend_from_slice(br#","harness":"#);
            if !push_json_str(out, &s.harness) {
                return false;
            }
            out.extend_from_slice(br#","machine":"#);
            if !push_json_str(out, &s.machine) {
                return false;
            }
        }
        EventRef::Turn(t) => {
            out.extend_from_slice(br#""t":"turn","session":"#);
            if !push_json_str(out, &t.session) {
                return false;
            }
            out.extend_from_slice(br#","harness":"#);
            if !push_json_str(out, &t.harness) {
                return false;
            }
            if let Some(model) = &t.model {
                out.extend_from_slice(br#","model":"#);
                if !push_json_str(out, model) {
                    return false;
                }
            }
            out.extend_from_slice(br#","ms":"#);
            push_u64_decimal(out, t.ms);
            out.extend_from_slice(br#","input_tokens":"#);
            push_u64_decimal(out, t.input_tokens);
            out.extend_from_slice(br#","output_tokens":"#);
            push_u64_decimal(out, t.output_tokens);
            out.extend_from_slice(br#","cache_read_tokens":"#);
            push_u64_decimal(out, t.cache_read_tokens);
            out.extend_from_slice(br#","cache_write_tokens":"#);
            push_u64_decimal(out, t.cache_write_tokens);
            out.extend_from_slice(br#","tool_calls":"#);
            push_u64_decimal(out, u64::from(t.tool_calls));
            out.extend_from_slice(br#","subagents":"#);
            push_u64_decimal(out, u64::from(t.subagents));
            if let Some(repo) = &t.repo {
                out.extend_from_slice(br#","repo":"#);
                if !push_json_str(out, repo) {
                    return false;
                }
            }
            if let Some(machine) = &t.machine {
                out.extend_from_slice(br#","machine":"#);
                if !push_json_str(out, machine) {
                    return false;
                }
            }
            if let Some(cost_usd) = t.cost_usd {
                out.extend_from_slice(br#","cost_usd":"#);
                if serde_json::to_writer(&mut *out, &cost_usd).is_err() {
                    return false;
                }
            }
            if let Some(outcome) = t.outcome {
                out.extend_from_slice(match outcome {
                    Outcome::Done => br#","outcome":"done""#,
                    Outcome::Failed => br#","outcome":"failed""#,
                    Outcome::Cancelled => br#","outcome":"cancelled""#,
                });
            }
        }
    }
    out.extend_from_slice(b"}}");
    true
}

pub(crate) fn canonicalize_record_line(text: &[u8], out: &mut Vec<u8>) -> bool {
    out.clear();
    if let Ok(record) = serde_json::from_slice::<RecordRef<'_>>(text) {
        return write_record_ref(&record, out);
    }
    if let Ok(record) = serde_json::from_slice::<Record>(text) {
        return serde_json::to_writer(&mut *out, &record).is_ok();
    }
    false
}

/// The next batch from `cursor`, within `max_records` and `max_bytes`; None when nothing is
/// unsent. A line that is not a whole record this crate writes (cut short, edited by hand, from a
/// newer build) is passed over, so one bad line never holds the rest back; so is a line larger
/// than a body can hold.
pub fn next_batch(
    dir: &Path,
    install: &str,
    cursor: &Cursor,
    max_records: usize,
    max_bytes: usize,
) -> Option<Batch> {
    let header_len = HEAD_A.len().saturating_add(install.len()).saturating_add(HEAD_B.len());
    let empty_len = header_len.saturating_add(TAIL.len());
    let mut body = Vec::new();
    let mut records = 0usize;
    let mut moved: Option<Cursor> = None;
    let mut rest = Vec::new();
    let mut canonical = Vec::new();
    'files: for name in crate::spool::files(dir) {
        let start = cursor.get(&name).copied().unwrap_or(0);
        let Ok(mut file) = std::fs::File::open(dir.join(&name)) else { continue };
        let len = file.metadata().map(|m| m.len()).unwrap_or(0);
        if len <= start || file.seek(SeekFrom::Start(start)).is_err() {
            continue;
        }
        // At most one body's worth past the cursor: what does not fit waits for the next batch.
        let cap = u64::try_from(max_bytes).unwrap_or(u64::MAX).saturating_mul(2);
        let to_read = usize::try_from(len.saturating_sub(start).min(cap)).unwrap_or(0);
        rest.clear();
        if rest.capacity() < to_read {
            rest.reserve(to_read.saturating_sub(rest.capacity()));
        }
        if file.take(cap).read_to_end(&mut rest).is_err() {
            continue;
        }
        if canonical.capacity() == 0 {
            canonical.reserve(512);
        }
        let mut offset = start;
        let mut file_changed = false;
        let mut hit_limit = false;
        for line in rest.split_inclusive(|b| *b == b'\n') {
            // A line still being written (no newline yet) waits.
            if line.last() != Some(&b'\n') {
                break;
            }
            let advance = u64::try_from(line.len()).unwrap_or(u64::MAX);
            let text = line.strip_suffix(b"\n").unwrap_or(line);
            if !canonicalize_record_line(text, &mut canonical) {
                offset = offset.saturating_add(advance);
                file_changed = true;
                continue;
            }
            let comma = usize::from(records > 0);
            if empty_len.saturating_add(canonical.len()).saturating_add(1) > max_bytes {
                // Never fits: passed over.
                offset = offset.saturating_add(advance);
                file_changed = true;
                continue;
            }
            let current_len = if body.is_empty() { header_len } else { body.len() };
            if records >= max_records
                || current_len
                    .saturating_add(comma)
                    .saturating_add(canonical.len())
                    .saturating_add(TAIL.len())
                    > max_bytes
            {
                hit_limit = true;
                break;
            }
            if body.is_empty() {
                body.reserve(
                    4096.max(header_len.saturating_add(canonical.len()).saturating_add(TAIL.len())),
                );
                body.extend_from_slice(HEAD_A);
                body.extend_from_slice(install.as_bytes());
                body.extend_from_slice(HEAD_B);
            }
            if comma == 1 {
                body.push(b',');
            }
            body.extend_from_slice(&canonical);
            records = records.saturating_add(1);
            offset = offset.saturating_add(advance);
            file_changed = true;
        }
        if file_changed {
            moved.get_or_insert_with(|| cursor.clone()).insert(name, offset);
        }
        if hit_limit {
            break 'files;
        }
    }
    let moved = moved?;
    if body.is_empty() {
        body.reserve(empty_len);
        body.extend_from_slice(HEAD_A);
        body.extend_from_slice(install.as_bytes());
        body.extend_from_slice(HEAD_B);
    }
    body.extend_from_slice(TAIL);
    Some(Batch { body, records, cursor: moved })
}

/// What one upload call got back.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Sent {
    /// 2xx: stored (or already stored).
    Accepted { accepted: u64, duplicates: u64 },
    /// 4xx other than 401/403/404: the server refused this batch (`usage.invalid`,
    /// `usage.too_large`). Uploading stops until the next start or change.
    Refused { status: u16, code: Option<String> },
    /// 401, 403 or 404, or no sign-in: not signed in as a person, not in a sharing team, or
    /// sharing off on that server. Nothing is retried until the next round.
    Stopped { status: u16, code: Option<String> },
    /// 5xx or no answer: try again later, with backoff.
    Retry { why: String },
}

struct LenientOptStr<'a>(Option<Cow<'a, str>>);

impl<'de: 'a, 'a> Deserialize<'de> for LenientOptStr<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StrVisitor;
        impl<'de> Visitor<'de> for StrVisitor {
            type Value = LenientOptStr<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Borrowed(v))))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Owned(v.to_owned()))))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Owned(v))))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientOptStr(None))
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientOptStr(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientOptStr(None))
            }
        }
        deserializer.deserialize_any(StrVisitor)
    }
}

struct RefusalBody<'a>(Option<Cow<'a, str>>);

impl<'de: 'a, 'a> Deserialize<'de> for RefusalBody<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BodyVisitor;
        impl<'de> Visitor<'de> for BodyVisitor {
            type Value = RefusalBody<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a json value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut code = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key == "code" {
                        code = map.next_value::<LenientOptStr<'de>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(RefusalBody(code))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(RefusalBody(None))
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(RefusalBody(None))
            }
        }
        deserializer.deserialize_any(BodyVisitor)
    }
}

struct LenientU64(u64);

impl<'de> Deserialize<'de> for LenientU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct U64Visitor;
        impl<'de> Visitor<'de> for U64Visitor {
            type Value = LenientU64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(LenientU64(v))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientU64(u64::try_from(v).unwrap_or(0)))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LenientU64(0))
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LenientU64(0))
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(LenientU64(0))
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientU64(0))
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LenientU64(0))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientU64(0))
            }
        }
        deserializer.deserialize_any(U64Visitor)
    }
}

#[derive(Default)]
struct AcceptedBody {
    accepted: u64,
    duplicates: u64,
}

impl<'de> Deserialize<'de> for AcceptedBody {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct AcceptedVisitor;
        impl<'de> Visitor<'de> for AcceptedVisitor {
            type Value = AcceptedBody;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a json value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut accepted = 0u64;
                let mut duplicates = 0u64;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "accepted" => accepted = map.next_value::<LenientU64>()?.0,
                        "duplicates" => duplicates = map.next_value::<LenientU64>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(AcceptedBody { accepted, duplicates })
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(AcceptedBody::default())
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(AcceptedBody::default())
            }
        }
        deserializer.deserialize_any(AcceptedVisitor)
    }
}

/// The platform's refusal code, kept only when it is a plain dotted token.
pub fn refusal_code(body: &[u8]) -> Option<String> {
    let parsed = serde_json::from_slice::<RefusalBody<'_>>(body).ok()?;
    let code = parsed.0?;
    let valid = code.len() <= 64
        && code.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'_');
    valid.then(|| code.into_owned())
}

/// [`Sent`] for an HTTP answer.
pub fn classify(status: u16, body: &[u8]) -> Sent {
    match status {
        200..=299 => {
            let answer = serde_json::from_slice::<AcceptedBody>(body).unwrap_or_default();
            Sent::Accepted { accepted: answer.accepted, duplicates: answer.duplicates }
        }
        401 | 403 | 404 => Sent::Stopped { status, code: refusal_code(body) },
        400..=499 => Sent::Refused { status, code: refusal_code(body) },
        _ => Sent::Retry { why: format!("HTTP {status}") },
    }
}

/// Sends one upload body; the acpmux daemon's posts it with the person's cmux sign-in.
pub trait Sender {
    fn send(&self, body: Vec<u8>) -> impl Future<Output = Sent> + Send;
}

/// How an upload round ended.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Round {
    pub batches: u32,
    pub records: u64,
    pub accepted: u64,
    pub duplicates: u64,
    /// The answer that ended the round early (None: everything unsent went).
    pub ended: Option<Sent>,
}

/// Sends every unsent batch in `dir`, oldest first, moving the cursor past each accepted one and
/// stopping at the first that is not.
pub async fn upload<S: Sender>(dir: &Path, install: &str, sender: &S) -> Round {
    upload_with(dir, install, sender, MAX_RECORDS, MAX_BODY_BYTES).await
}

/// [`upload`] with its limits (tests).
pub async fn upload_with<S: Sender>(
    dir: &Path,
    install: &str,
    sender: &S,
    max_records: usize,
    max_bytes: usize,
) -> Round {
    let mut round = Round { batches: 0, records: 0, accepted: 0, duplicates: 0, ended: None };
    let mut cursor = read_cursor(dir);
    // Bounded: each batch moves the cursor forward, and a round stops after this many.
    for _ in 0..10_000 {
        let Some(batch) = next_batch(dir, install, &cursor, max_records, max_bytes) else { break };
        if batch.records == 0 {
            // Only lines passed over: move past them without a call.
            cursor = batch.cursor;
            let _ = write_cursor(dir, &cursor);
            continue;
        }
        match sender.send(batch.body).await {
            Sent::Accepted { accepted, duplicates } => {
                cursor = batch.cursor;
                if let Err(e) = write_cursor(dir, &cursor) {
                    round.ended = Some(Sent::Retry { why: format!("cursor not written: {e}") });
                    return round;
                }
                round.batches = round.batches.saturating_add(1);
                round.records =
                    round.records.saturating_add(u64::try_from(batch.records).unwrap_or(u64::MAX));
                round.accepted = round.accepted.saturating_add(accepted);
                round.duplicates = round.duplicates.saturating_add(duplicates);
            }
            other => {
                round.ended = Some(other);
                return round;
            }
        }
    }
    round
}
