//! Claude Code transcripts (`~/.claude/projects/<project>/<session>.jsonl`): which of their
//! lines start a turn, and what such a line asked.
//!
//! A transcript is told by its lines' shape, not by a flag: a line with no acpmux head that is a
//! `{"type":"user",...}` record whose message is a person's text starts a turn. Of the user
//! records Claude Code writes, these do not:
//!
//! - a tool's result (`toolUseResult`, or a `tool_result` block in the content);
//! - a line the harness made, not the person: `isMeta` (skill bodies, system reminders, local
//!   command caveats), `isCompactSummary` and `isVisibleInTranscriptOnly` (the summary a
//!   compaction put in place of the conversation), and a background task's notification
//!   (`origin.kind` `task-notification`, `promptSource` `system`, or text that starts
//!   `<task-notification>`);
//! - a subagent's line (`isSidechain`), which is the subagent's conversation, not this one's;
//! - a slash command's output (`<local-command-stdout>`) and the marker an interrupt leaves
//!   (`[Request interrupted by user`).
//!
//! A slash command a person typed (`<command-name>`) does start one.

use serde::Deserialize;
use serde_json::Value;
use std::borrow::Cow;
use std::sync::LazyLock;

/// Starts of a person's text that the harness wrote, not the person.
const NOT_ASKED: [&str; 5] = [
    "<task-notification>",
    "<local-command-stdout>",
    "<local-command-stderr>",
    "<local-command-caveat>",
    "[Request interrupted by user",
];

static USER_TYPE_FINDER: LazyLock<memchr::memmem::Finder<'static>> =
    LazyLock::new(|| memchr::memmem::Finder::new(br#""type":"user""#));
static TOOL_RESULT_FINDER: LazyLock<memchr::memmem::Finder<'static>> =
    LazyLock::new(|| memchr::memmem::Finder::new(br#""type":"tool_result""#));

/// Marks any present JSON field (including `null`) as `true`; absent fields default to `false`.
fn deserialize_present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    let _ = serde::de::IgnoredAny::deserialize(d)?;
    Ok(true)
}

/// Borrowed JSON string field that distinguishes an absent key from a present non-string
/// (including JSON `null`), matching `Value::get(k)` semantics without allocating a DOM.
#[derive(Default)]
pub(crate) enum FieldStr<'a> {
    #[default]
    Absent,
    Str(Cow<'a, str>),
    Other,
}

impl FieldStr<'_> {
    pub(crate) fn is_present(&self) -> bool {
        !matches!(self, Self::Absent)
    }

    pub(crate) fn as_str(&self) -> Option<&str> {
        match self {
            Self::Str(s) => Some(s.as_ref()),
            Self::Absent | Self::Other => None,
        }
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for FieldStr<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct FieldStrVisitor<'a>(std::marker::PhantomData<&'a str>);

        impl<'de: 'a, 'a> serde::de::Visitor<'de> for FieldStrVisitor<'a> {
            type Value = FieldStr<'a>;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(FieldStr::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(FieldStr::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(FieldStr::Str(Cow::Owned(v)))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(FieldStr::Other)
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(FieldStr::Other)
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(FieldStr::Other)
            }
        }

        d.deserialize_any(FieldStrVisitor(std::marker::PhantomData))
    }
}

#[derive(Deserialize)]
struct OriginProbe<'a> {
    #[serde(borrow)]
    kind: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct BlockProbe<'a> {
    #[serde(rename = "type", default, borrow)]
    kind: FieldStr<'a>,
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ContentProbe<'a> {
    #[serde(borrow)]
    Text(Cow<'a, str>),
    #[serde(borrow)]
    Blocks(Vec<BlockProbe<'a>>),
    Other(serde::de::IgnoredAny),
}

#[derive(Deserialize)]
struct MessageProbe<'a> {
    #[serde(borrow)]
    role: Option<Cow<'a, str>>,
    #[serde(borrow)]
    content: Option<ContentProbe<'a>>,
}

#[derive(Deserialize)]
struct UserProbe<'a> {
    #[serde(rename = "type", borrow)]
    kind_type: Option<Cow<'a, str>>,
    #[serde(rename = "kind", default, deserialize_with = "deserialize_present")]
    kind_present: bool,
    #[serde(rename = "isMeta")]
    is_meta: Option<Value>,
    #[serde(rename = "isSidechain")]
    is_sidechain: Option<Value>,
    #[serde(rename = "isCompactSummary")]
    is_compact_summary: Option<Value>,
    #[serde(rename = "isVisibleInTranscriptOnly")]
    is_visible_only: Option<Value>,
    #[serde(rename = "toolUseResult", default, deserialize_with = "deserialize_present")]
    tool_use_result_present: bool,
    #[serde(borrow)]
    origin: Option<OriginProbe<'a>>,
    #[serde(rename = "promptSource", borrow)]
    prompt_source: Option<Cow<'a, str>>,
    #[serde(borrow)]
    message: Option<MessageProbe<'a>>,
}

fn starts_turn_probe(p: &UserProbe<'_>) -> bool {
    if p.kind_type.as_deref() != Some("user") || p.kind_present {
        return false;
    }
    let is_true = |v: &Option<Value>| v.as_ref().and_then(Value::as_bool) == Some(true);
    if is_true(&p.is_meta)
        || is_true(&p.is_sidechain)
        || is_true(&p.is_compact_summary)
        || is_true(&p.is_visible_only)
        || p.tool_use_result_present
        || p.origin.as_ref().and_then(|o| o.kind.as_deref()) == Some("task-notification")
        || p.prompt_source.as_deref() == Some("system")
    {
        return false;
    }
    let Some(msg) = &p.message else { return false };
    if msg.role.as_deref().is_some_and(|r| r != "user") {
        return false;
    }
    match msg.content.as_ref() {
        Some(ContentProbe::Text(s)) => {
            let head = s.trim_start();
            !NOT_ASKED.iter().any(|pref| head.starts_with(pref))
        }
        Some(ContentProbe::Blocks(blocks)) => {
            let mut text = String::new();
            let mut image = false;
            for b in blocks {
                match b.kind.as_str() {
                    Some("text") => {
                        if !text.is_empty() {
                            text.push('\n');
                        }
                        if let Some(t) = b.text.as_deref() {
                            text.push_str(t);
                        }
                    }
                    Some("image") => image = true,
                    Some("tool_result") => return false,
                    _ => {}
                }
            }
            if text.is_empty() && image {
                text.push_str("[image]");
            }
            if text.is_empty() && !blocks.iter().any(|b| b.kind.is_present()) {
                return false;
            }
            let head = text.trim_start();
            !NOT_ASKED.iter().any(|pref| head.starts_with(pref))
        }
        _ => false,
    }
}

/// Whether a line that is not an acpmux record starts a turn of a Claude Code transcript.
pub(crate) fn starts_turn(line: &[u8]) -> bool {
    // Most lines are not user records, and of those most are tool results: neither is parsed.
    // Inside a JSON string a quote is escaped, so these bytes are the record's own keys.
    if USER_TYPE_FINDER.find(line).is_none() || TOOL_RESULT_FINDER.find(line).is_some() {
        return false;
    }
    match serde_json::from_slice::<UserProbe<'_>>(line) {
        Ok(p) => starts_turn_probe(&p),
        Err(_) => serde_json::from_slice::<Value>(line).is_ok_and(|v| asked(&v).is_some()),
    }
}

/// What a transcript's user record asked, when it is a person's prompt (see the module's
/// rules); an image with no text is `[image]`.
pub(crate) fn asked(v: &Value) -> Option<String> {
    if v.get("type")?.as_str()? != "user" || v.get("kind").is_some() {
        return None;
    }
    let set = |k: &str| v.get(k).and_then(Value::as_bool) == Some(true);
    if ["isMeta", "isSidechain", "isCompactSummary", "isVisibleInTranscriptOnly"]
        .into_iter()
        .any(set)
        || v.get("toolUseResult").is_some()
        || v.get("origin").and_then(|o| o.get("kind")).and_then(Value::as_str)
            == Some("task-notification")
        || v.get("promptSource").and_then(Value::as_str) == Some("system")
    {
        return None;
    }
    let message = v.get("message")?;
    if message.get("role").and_then(Value::as_str).is_some_and(|r| r != "user") {
        return None;
    }
    let text = match message.get("content")? {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => {
            let mut text = String::new();
            let mut image = false;
            for b in blocks {
                match b.get("type").and_then(Value::as_str) {
                    Some("text") => {
                        if !text.is_empty() {
                            text.push('\n');
                        }
                        text.push_str(b.get("text").and_then(Value::as_str).unwrap_or(""));
                    }
                    Some("image") => image = true,
                    Some("tool_result") => return None,
                    _ => {}
                }
            }
            if text.is_empty() && image {
                text.push_str("[image]");
            }
            if text.is_empty() && !blocks.iter().any(|b| b.get("type").is_some()) {
                return None;
            }
            text
        }
        _ => return None,
    };
    let head = text.trim_start();
    if NOT_ASKED.iter().any(|p| head.starts_with(p)) {
        return None;
    }
    Some(text)
}

/// A transcript line's `timestamp` (RFC 3339, as Claude Code writes it:
/// `2026-11-23T09:42:00.123Z`) in ms since 1970.
pub(crate) fn timestamp_ms(v: &Value) -> Option<u64> {
    parse_rfc3339(v.get("timestamp")?.as_str()?)
}

#[inline]
fn digit_at(b: &[u8], i: usize) -> Option<i64> {
    let d = b.get(i)?.checked_sub(b'0')?;
    (d <= 9).then_some(i64::from(d))
}

#[inline]
fn parse_2(b: &[u8], i: usize) -> Option<i64> {
    let hi = digit_at(b, i)?;
    let lo = digit_at(b, i.checked_add(1)?)?;
    hi.checked_mul(10)?.checked_add(lo)
}

#[inline]
fn parse_4(b: &[u8], i: usize) -> Option<i64> {
    let hi = parse_2(b, i)?;
    let lo = parse_2(b, i.checked_add(2)?)?;
    hi.checked_mul(100)?.checked_add(lo)
}

fn parse_rfc3339(s: &str) -> Option<u64> {
    let b = s.as_bytes();
    let sep = |i: usize, c: &[u8]| b.get(i).is_some_and(|x| c.contains(x));
    if !(sep(4, b"-") && sep(7, b"-") && sep(10, b"Tt ") && sep(13, b":") && sep(16, b":")) {
        return None;
    }
    let (y, mo, d) = (parse_4(b, 0)?, parse_2(b, 5)?, parse_2(b, 8)?);
    let (h, mi, sec) = (parse_2(b, 11)?, parse_2(b, 14)?, parse_2(b, 17)?);
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || sec > 60 {
        return None;
    }
    let mut i = 19usize;
    let mut ms = 0i64;
    if sep(i, b".") {
        i = i.checked_add(1)?;
        let start = i;
        while b.get(i).is_some_and(u8::is_ascii_digit) {
            i = i.checked_add(1)?;
        }
        let frac = b.get(start..i)?;
        for k in 0..3 {
            let dig = frac.get(k).and_then(|c| c.checked_sub(b'0')).map_or(0, i64::from);
            ms = ms.checked_mul(10)?.checked_add(dig)?;
        }
    }
    let offset_min = match b.get(i)? {
        b'Z' | b'z' if i.checked_add(1) == Some(b.len()) => 0,
        c @ (b'+' | b'-') if i.checked_add(6) == Some(b.len()) && sep(i.checked_add(3)?, b":") => {
            let m = parse_2(b, i.checked_add(1)?)?
                .checked_mul(60)?
                .checked_add(parse_2(b, i.checked_add(4)?)?)?;
            if *c == b'+' { m } else { m.checked_neg()? }
        }
        _ => return None,
    };
    // Days from 1970-01-01 to the date (Howard Hinnant's days_from_civil).
    let y = if mo <= 2 { y.checked_sub(1)? } else { y };
    let era = y.div_euclid(400);
    let yoe = y.checked_sub(era.checked_mul(400)?)?;
    let mp = mo.checked_add(9)?.checked_rem(12)?;
    let doy =
        mp.checked_mul(153)?.checked_add(2)?.checked_div(5)?.checked_add(d)?.checked_sub(1)?;
    let doe = yoe
        .checked_mul(365)?
        .checked_add(yoe.checked_div(4)?)?
        .checked_sub(yoe.checked_div(100)?)?
        .checked_add(doy)?;
    let days = era.checked_mul(146_097)?.checked_add(doe)?.checked_sub(719_468)?;
    let secs = days
        .checked_mul(86_400)?
        .checked_add(h.checked_mul(3600)?)?
        .checked_add(mi.checked_mul(60)?)?
        .checked_add(sec)?
        .checked_sub(offset_min.checked_mul(60)?)?;
    u64::try_from(secs.checked_mul(1000)?.checked_add(ms)?).ok()
}

#[cfg(test)]
#[path = "claude_tests.rs"]
mod tests;
