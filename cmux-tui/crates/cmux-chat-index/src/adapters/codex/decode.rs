//! Zero-DOM `serde` decoders for Codex rollout JSONL lines.

use std::borrow::Cow;
use std::fmt;

use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::json_scan::{
    OptCowStr, OptObj, OptStr, ScanFlow, ignore_json_variants, is_valid_simple_json_str,
    valid_unescaped_str, visit_top_level,
};
use crate::text::prompt_str;

/// The prefix the Codex IDE extension puts before the typed request.
pub(super) const REQUEST_MARKER: &str = "## My request for Codex:";

pub(super) fn request_from_str(text: &str) -> Option<String> {
    let request = text
        .find(REQUEST_MARKER)
        .and_then(|at| text.get(at.saturating_add(REQUEST_MARKER.len())..))
        .unwrap_or(text);
    prompt_str(request)
}

/// Zero-DOM deserializer for Codex `content` / `message` fields that strips
/// `REQUEST_MARKER` without building a `serde_json::Value` tree.
#[derive(Default)]
pub(super) struct CodexRequestField(pub(super) Option<String>);

impl<'de> de::Deserialize<'de> for CodexRequestField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ReqVisitor;
        impl<'de> Visitor<'de> for ReqVisitor {
            type Value = CodexRequestField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a Codex request string or parts array")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(CodexRequestField(request_from_str(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut single: Option<String> = None;
                let mut joined: Option<String> = None;
                while let Some(part) = seq.next_element::<CodexContentPart>()? {
                    if matches!(part.kind.as_deref(), Some("input_text" | "text"))
                        && let Some(text) = part.text
                    {
                        if let Some(buf) = &mut joined {
                            buf.push('\n');
                            buf.push_str(&text);
                        } else if let Some(mut first) = single.take() {
                            first.push('\n');
                            first.push_str(&text);
                            joined = Some(first);
                        } else {
                            single = Some(text);
                        }
                    }
                }
                let text = joined.as_deref().or(single.as_deref()).unwrap_or_default();
                Ok(CodexRequestField(request_from_str(text)))
            }
            ignore_json_variants!(non_str_seq => CodexRequestField(None));
        }
        deserializer.deserialize_any(ReqVisitor)
    }
}

#[derive(Default)]
struct CodexContentPart {
    kind: Option<String>,
    text: Option<String>,
}

impl<'de> de::Deserialize<'de> for CodexContentPart {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PartVisitor;
        impl<'de> Visitor<'de> for PartVisitor {
            type Value = CodexContentPart;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a content part")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind = None;
                let mut text = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => kind = map.next_value::<OptStr>()?.0,
                        "text" => text = map.next_value::<OptStr>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(CodexContentPart { kind, text })
            }
            ignore_json_variants!(non_map => CodexContentPart::default());
        }
        deserializer.deserialize_any(PartVisitor)
    }
}

#[derive(Default)]
struct SubagentSource {
    has_subagent: bool,
}

impl<'de> de::Deserialize<'de> for SubagentSource {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SrcVisitor;
        impl<'de> Visitor<'de> for SrcVisitor {
            type Value = SubagentSource;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("source object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut has_subagent = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    let _ = map.next_value::<IgnoredAny>()?;
                    if key.as_ref() == "subagent" {
                        has_subagent = true;
                    }
                }
                Ok(SubagentSource { has_subagent })
            }
        }
        deserializer.deserialize_map(SrcVisitor)
    }
}

#[derive(Default)]
pub(super) struct CodexMetaPayload {
    pub(super) id: Option<String>,
    pub(super) cwd: Option<String>,
    pub(super) originator: Option<String>,
    pub(super) timestamp: Option<String>,
    pub(super) source_subagent: bool,
    pub(super) thread_source: Option<String>,
}

impl<'de> de::Deserialize<'de> for CodexMetaPayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PayloadVisitor;
        impl<'de> Visitor<'de> for PayloadVisitor {
            type Value = CodexMetaPayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("session_meta payload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CodexMetaPayload::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "id" => out.id = map.next_value::<OptStr>()?.0,
                        "cwd" => out.cwd = map.next_value::<OptStr>()?.0,
                        "originator" => out.originator = map.next_value::<OptStr>()?.0,
                        "timestamp" => out.timestamp = map.next_value::<OptStr>()?.0,
                        "source" => {
                            out.source_subagent = map
                                .next_value::<OptObj<SubagentSource>>()?
                                .0
                                .is_some_and(|s| s.has_subagent);
                        }
                        "thread_source" => out.thread_source = map.next_value::<OptStr>()?.0,
                        _ => {
                            // Skips huge `instructions` field without allocating.
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(PayloadVisitor)
    }
}

#[derive(Default)]
pub(super) struct CodexFirstLine {
    pub(super) kind: Option<String>,
    pub(super) timestamp: Option<String>,
    pub(super) id: Option<String>,
    pub(super) has_payload: bool,
    pub(super) payload: Option<CodexMetaPayload>,
}

impl<'de> de::Deserialize<'de> for CodexFirstLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FirstVisitor;
        impl<'de> Visitor<'de> for FirstVisitor {
            type Value = CodexFirstLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("first rollout record")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = CodexFirstLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "timestamp" => out.timestamp = map.next_value::<OptStr>()?.0,
                        "id" => out.id = map.next_value::<OptStr>()?.0,
                        "payload" => {
                            out.has_payload = true;
                            out.payload = map.next_value::<OptObj<CodexMetaPayload>>()?.0;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
            ignore_json_variants!(non_map => CodexFirstLine::default());
        }
        deserializer.deserialize_any(FirstVisitor)
    }
}

#[derive(Default)]
pub(super) struct UserMessagePayload {
    pub(super) message: CodexRequestField,
}

impl<'de> de::Deserialize<'de> for UserMessagePayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PayloadVisitor;
        impl<'de> Visitor<'de> for PayloadVisitor {
            type Value = UserMessagePayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("user_message payload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut message = CodexRequestField::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "message" {
                        message = map.next_value::<CodexRequestField>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(UserMessagePayload { message })
            }
        }
        deserializer.deserialize_map(PayloadVisitor)
    }
}

#[derive(Default)]
pub(super) struct UserMessageLine {
    pub(super) payload: Option<UserMessagePayload>,
}

impl<'de> de::Deserialize<'de> for UserMessageLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = UserMessageLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("user_message line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut payload = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "payload" {
                        payload = map.next_value::<OptObj<UserMessagePayload>>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(UserMessageLine { payload })
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

#[derive(Default)]
struct ContentItemKinds {
    typed: bool,
}

impl<'de> de::Deserialize<'de> for ContentItemKinds {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct KindsVisitor;
        impl<'de> Visitor<'de> for KindsVisitor {
            type Value = ContentItemKinds;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("content_item_kinds array")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut has_user_text = false;
                let mut all_user = true;
                while let Some(item) = seq.next_element::<OptCowStr<'de>>()? {
                    match item.0.as_deref() {
                        Some("user.text") => has_user_text = true,
                        Some(kind) if kind.starts_with("user.") => {}
                        _ => all_user = false,
                    }
                }
                Ok(ContentItemKinds { typed: has_user_text && all_user })
            }
            ignore_json_variants!(non_seq => ContentItemKinds::default());
        }
        deserializer.deserialize_any(KindsVisitor)
    }
}

#[derive(Default)]
struct MetadataPassthrough {
    typed: bool,
}

impl<'de> de::Deserialize<'de> for MetadataPassthrough {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MetaVisitor;
        impl<'de> Visitor<'de> for MetaVisitor {
            type Value = MetadataPassthrough;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("metadata passthrough object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut typed = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "content_item_kinds" {
                        typed = map.next_value::<ContentItemKinds>()?.typed;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(MetadataPassthrough { typed })
            }
        }
        deserializer.deserialize_map(MetaVisitor)
    }
}

#[derive(Default)]
pub(super) struct TypedPromptPayload {
    pub(super) kind: Option<String>,
    pub(super) role: Option<String>,
    pub(super) typed_kinds: bool,
    pub(super) content: CodexRequestField,
}

impl<'de> de::Deserialize<'de> for TypedPromptPayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PayloadVisitor;
        impl<'de> Visitor<'de> for PayloadVisitor {
            type Value = TypedPromptPayload;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("response_item payload")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = TypedPromptPayload::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "role" => out.role = map.next_value::<OptStr>()?.0,
                        "internal_chat_message_metadata_passthrough" => {
                            out.typed_kinds = map
                                .next_value::<OptObj<MetadataPassthrough>>()?
                                .0
                                .is_some_and(|m| m.typed);
                        }
                        "content" => out.content = map.next_value::<CodexRequestField>()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(PayloadVisitor)
    }
}

#[derive(Default)]
pub(super) struct TypedPromptLine {
    pub(super) kind: Option<String>,
    pub(super) payload: Option<TypedPromptPayload>,
}

impl<'de> de::Deserialize<'de> for TypedPromptLine {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = TypedPromptLine;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("response_item line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = TypedPromptLine::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => out.kind = map.next_value::<OptStr>()?.0,
                        "payload" => {
                            out.payload = map.next_value::<OptObj<TypedPromptPayload>>()?.0;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

#[derive(Default)]
pub(super) struct SessionIndexLine<'a> {
    pub(super) id: Option<Cow<'a, str>>,
    pub(super) thread_name: Option<Cow<'a, str>>,
}

impl<'de> de::Deserialize<'de> for SessionIndexLine<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LineVisitor;
        impl<'de> Visitor<'de> for LineVisitor {
            type Value = SessionIndexLine<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("session_index line")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut id = None;
                let mut thread_name = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "id" => id = map.next_value::<OptCowStr<'de>>()?.0,
                        "thread_name" => thread_name = map.next_value::<OptCowStr<'de>>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(SessionIndexLine { id, thread_name })
            }
        }
        deserializer.deserialize_map(LineVisitor)
    }
}

/// Fast SWAR-validated parser for Codex line 1 (`session_meta`), skipping huge
/// `"instructions"` strings at SIMD `memchr` + SWAR speed without invoking
/// `serde_json::IgnoredAny`. Falls back to `serde_json::from_slice::<CodexFirstLine>`
/// whenever any non-trivial JSON token or escape is encountered.
pub(super) fn parse_first_line(bytes: &[u8]) -> Option<CodexFirstLine> {
    if bytes.is_empty() {
        return None;
    }
    let mut out = CodexFirstLine::default();
    let mut payload_slice: Option<&[u8]> = None;
    let fast = visit_top_level(bytes, |key, val| match key {
        b"type" => {
            if let Some(s) = valid_unescaped_str(val) {
                out.kind = Some(s.to_owned());
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"timestamp" => {
            if let Some(s) = valid_unescaped_str(val) {
                out.timestamp = Some(s.to_owned());
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"id" => {
            if let Some(s) = valid_unescaped_str(val) {
                out.id = Some(s.to_owned());
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"payload" => {
            out.has_payload = true;
            if val.first() == Some(&b'{') {
                payload_slice = Some(val);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => {
            if is_valid_simple_json_str(val) {
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
    });
    if fast == ScanFlow::Continue
        && out.kind.as_deref() == Some("session_meta")
        && let Some(pslice) = payload_slice
    {
        let mut payload = CodexMetaPayload::default();
        let pfast = visit_top_level(pslice, |key, val| match key {
            b"id" => {
                if let Some(s) = valid_unescaped_str(val) {
                    payload.id = Some(s.to_owned());
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"cwd" => {
                if let Some(s) = valid_unescaped_str(val) {
                    payload.cwd = Some(s.to_owned());
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"originator" => {
                if let Some(s) = valid_unescaped_str(val) {
                    payload.originator = Some(s.to_owned());
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"timestamp" => {
                if let Some(s) = valid_unescaped_str(val) {
                    payload.timestamp = Some(s.to_owned());
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"thread_source" => {
                if let Some(s) = valid_unescaped_str(val) {
                    payload.thread_source = Some(s.to_owned());
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"instructions" => {
                if is_valid_simple_json_str(val) {
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            _ => ScanFlow::Fallback,
        });
        if pfast == ScanFlow::Continue {
            out.payload = Some(payload);
            return Some(out);
        }
    }
    serde_json::from_slice(bytes).ok()
}

/// Fast SWAR-validated parser for current Codex `response_item` user prompt lines.
/// When `need_title` is `false`, returns `Some(None)` on a valid typed user prompt
/// without allocating a title `String`. Returns `None` if the line is not a typed
/// user prompt (after falling back to `serde_json` on any non-trivial JSON token).
pub(super) fn parse_typed_prompt(line: &[u8], need_title: bool) -> Option<Option<String>> {
    if let Some(fast_res) = parse_typed_prompt_fast(line, need_title) {
        return fast_res;
    }
    let record: TypedPromptLine = serde_json::from_slice(line).ok()?;
    if record.kind.as_deref() != Some("response_item") {
        return None;
    }
    let payload = record.payload?;
    if payload.kind.as_deref() != Some("message")
        || payload.role.as_deref() != Some("user")
        || !payload.typed_kinds
    {
        return None;
    }
    let prompt = payload.content.0?;
    Some(if need_title { Some(prompt) } else { None })
}

fn parse_typed_prompt_fast(line: &[u8], need_title: bool) -> Option<Option<Option<String>>> {
    let mut is_response_item = false;
    let mut payload_slice: Option<&[u8]> = None;
    let fast = visit_top_level(line, |key, val| match key {
        b"type" => {
            if let Some(s) = valid_unescaped_str(val) {
                is_response_item = s == "response_item";
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"payload" => {
            if val.first() == Some(&b'{') {
                payload_slice = Some(val);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"timestamp" => {
            if is_valid_simple_json_str(val) {
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        _ => ScanFlow::Fallback,
    });
    if fast != ScanFlow::Continue {
        return None;
    }
    if !is_response_item {
        return Some(None);
    }
    let pslice = payload_slice?;
    let mut is_msg = false;
    let mut is_user = false;
    let mut meta_slice: Option<&[u8]> = None;
    let mut content_slice: Option<&[u8]> = None;
    let pfast = visit_top_level(pslice, |key, val| match key {
        b"type" => {
            if let Some(s) = valid_unescaped_str(val) {
                is_msg = s == "message";
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"role" => {
            if let Some(s) = valid_unescaped_str(val) {
                is_user = s == "user";
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"internal_chat_message_metadata_passthrough" => {
            if val.first() == Some(&b'{') {
                meta_slice = Some(val);
                ScanFlow::Continue
            } else {
                ScanFlow::Fallback
            }
        }
        b"content" => {
            content_slice = Some(val);
            ScanFlow::Continue
        }
        _ => ScanFlow::Fallback,
    });
    if pfast != ScanFlow::Continue {
        return None;
    }
    if !is_msg || !is_user {
        return Some(None);
    }
    let mslice = meta_slice?;
    let mut kinds_slice: Option<&[u8]> = None;
    let mfast = visit_top_level(mslice, |key, val| match key {
        b"content_item_kinds" => {
            kinds_slice = Some(val);
            ScanFlow::Continue
        }
        _ => ScanFlow::Fallback,
    });
    if mfast != ScanFlow::Continue {
        return None;
    }
    let kslice = kinds_slice?.strip_prefix(b"[")?.strip_suffix(b"]")?.trim_ascii();
    if kslice != b"\"user.text\"" {
        return None;
    }
    let cslice = content_slice?;
    let text = if let Some(s) = valid_unescaped_str(cslice) {
        s
    } else {
        let inner = cslice.strip_prefix(b"[")?.strip_suffix(b"]")?.trim_ascii();
        if inner.first() != Some(&b'{') || inner.last() != Some(&b'}') {
            return None;
        }
        let mut pkind: Option<&str> = None;
        let mut ptext: Option<&str> = None;
        let cfast = visit_top_level(inner, |key, val| match key {
            b"type" => {
                if let Some(s) = valid_unescaped_str(val) {
                    pkind = Some(s);
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            b"text" => {
                if let Some(s) = valid_unescaped_str(val) {
                    ptext = Some(s);
                    ScanFlow::Continue
                } else {
                    ScanFlow::Fallback
                }
            }
            _ => ScanFlow::Fallback,
        });
        if cfast != ScanFlow::Continue {
            return None;
        }
        if !matches!(pkind, Some("input_text" | "text")) {
            return Some(None);
        }
        match ptext {
            Some(t) => t,
            None => return Some(None),
        }
    };
    if !need_title {
        let req = text
            .find(REQUEST_MARKER)
            .and_then(|at| text.get(at.saturating_add(REQUEST_MARKER.len())..))
            .unwrap_or(text);
        let trimmed = req.trim();
        if trimmed.is_empty() || trimmed.starts_with('<') {
            return Some(None);
        }
        if !trimmed.contains("<cmux-") {
            return Some(Some(None));
        }
    }
    Some(request_from_str(text).map(|s| if need_title { Some(s) } else { None }))
}
