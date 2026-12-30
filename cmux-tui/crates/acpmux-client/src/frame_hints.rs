//! Borrowed frame hints, credit metadata, summary decoding, and zero-alloc JSON length sizing.

use crate::row_meta;
use crate::wire::ListKey;
use acpmux_list_types::{OriginState, Summary};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use std::borrow::Cow;
use std::collections::HashSet;
use std::io;

/// Credit metadata retained for a dequeued change without keeping the `Change<T>` payload alive.
pub(crate) struct ChangeCredit {
    pub(crate) sid: Option<String>,
    pub(crate) bytes: u64,
    pub(crate) charge: bool,
}

/// Static lowercase wire name for [`OriginState`], avoiding `format!("{:?}", state).to_lowercase()`.
pub(crate) const fn origin_state_str(state: OriginState) -> &'static str {
    match state {
        OriginState::Connected => "connected",
        OriginState::Down => "down",
        OriginState::Stale => "stale",
        OriginState::Removed => "removed",
    }
}

struct CountingWriter(usize);

impl io::Write for CountingWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(buf.len())
    }

    fn write_all(&mut self, buf: &[u8]) -> io::Result<()> {
        self.0 = self.0.saturating_add(buf.len());
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Computes the exact byte length `serde_json::to_vec(value)` would produce without allocating.
pub(crate) fn json_encoded_len<T: Serialize>(value: &T) -> Result<usize, serde_json::Error> {
    let mut counter = CountingWriter(0);
    serde_json::to_writer(&mut counter, value)?;
    Ok(counter.0)
}

#[derive(Deserialize)]
struct SidField<'a> {
    #[serde(default, borrow)]
    sid: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct SidSeqFields<'a> {
    #[serde(default, borrow)]
    sid: Option<&'a RawValue>,
    #[serde(default, borrow)]
    seq: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct DeltaEnvelopeRaw<'a> {
    #[serde(default, borrow)]
    sid: Option<&'a RawValue>,
    #[serde(default, borrow)]
    replay: Option<&'a RawValue>,
    #[serde(default, borrow)]
    ops: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct SummaryOpField {
    summary: Summary,
}

#[derive(Deserialize)]
struct GoneWhyField<'a> {
    #[serde(default, borrow)]
    why: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct UnknownOpFields<'a> {
    #[serde(default, borrow)]
    seq: Option<&'a RawValue>,
    #[serde(default, borrow, rename = "chatId")]
    chat_id: Option<&'a RawValue>,
    #[serde(default, borrow)]
    origin: Option<&'a RawValue>,
}

fn raw_as_str<'a>(raw: Option<&'a RawValue>) -> Option<Cow<'a, str>> {
    serde_json::from_str::<Cow<'a, str>>(raw?.get()).ok()
}

fn raw_as_u64(raw: Option<&RawValue>) -> Option<u64> {
    serde_json::from_str::<u64>(raw?.get()).ok()
}

/// Extracts only the top-level string `"sid"` from a JSON frame payload without building a `Value`.
pub(crate) fn sid_hint(payload: &[u8]) -> Option<Cow<'_, str>> {
    let fields = serde_json::from_slice::<SidField<'_>>(payload).ok()?;
    raw_as_str(fields.sid)
}

/// Extracts top-level `"sid"` and `"seq"` from an unknown frame without building a `Value`.
pub(crate) fn sid_seq_hint(payload: &[u8]) -> Option<(Option<Cow<'_, str>>, Option<u64>)> {
    let fields = serde_json::from_slice::<SidSeqFields<'_>>(payload).ok()?;
    Some((raw_as_str(fields.sid), raw_as_u64(fields.seq)))
}

/// Borrowed top-level fields of a `FrameKind::Delta` payload.
pub(crate) struct BorrowedDelta<'a> {
    pub(crate) sid: Cow<'a, str>,
    pub(crate) replay: Option<Cow<'a, str>>,
    pub(crate) ops: Option<&'a RawValue>,
}

/// Parses a delta frame envelope without allocating a full `serde_json::Value` DOM.
///
/// Returns `Ok(Some(delta))` for a JSON object, `Ok(None)` for valid non-object JSON
/// (matching `Value::get` returning `None`), and `Err(())` for invalid JSON.
pub(crate) fn parse_delta_envelope(payload: &[u8]) -> Result<Option<BorrowedDelta<'_>>, ()> {
    if let Ok(raw) = serde_json::from_slice::<DeltaEnvelopeRaw<'_>>(payload) {
        return Ok(Some(BorrowedDelta {
            sid: raw_as_str(raw.sid).unwrap_or(Cow::Borrowed("")),
            replay: raw_as_str(raw.replay),
            ops: raw.ops,
        }));
    }
    if serde_json::from_slice::<serde::de::IgnoredAny>(payload).is_ok() {
        Ok(None)
    } else {
        Err(())
    }
}

pub(crate) fn parse_ops_slice<'a>(raw: &'a RawValue) -> Option<Vec<&'a RawValue>> {
    serde_json::from_str::<Vec<&'a RawValue>>(raw.get()).ok()
}

pub(crate) fn parse_summary_op(raw: &str) -> Option<Summary> {
    serde_json::from_str::<SummaryOpField>(raw).ok().map(|field| field.summary)
}

pub(crate) fn parse_gone_why(raw: &str) -> Option<String> {
    let field = serde_json::from_str::<GoneWhyField<'_>>(raw).ok()?;
    raw_as_str(field.why).map(Cow::into_owned)
}

pub(crate) struct UnknownOpMeta<'a> {
    pub(crate) seq: Option<u64>,
    pub(crate) chat_id: Option<Cow<'a, str>>,
    pub(crate) origin: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct RawRowMetaFields<'a> {
    #[serde(default, borrow, rename = "lastActivity")]
    last_activity: Option<&'a RawValue>,
    #[serde(default, borrow, rename = "chatId")]
    chat_id: Option<&'a RawValue>,
    #[serde(default, borrow, rename = "sessionId")]
    session_id: Option<&'a RawValue>,
    #[serde(default, borrow)]
    origin: Option<&'a RawValue>,
    #[serde(default, borrow)]
    state: Option<&'a RawValue>,
}

/// Extracts [`row_meta::RowMeta`] directly from a raw JSON payload (`RawValue` / `RawJson`)
/// without allocating a full `serde_json::Value` DOM.
pub(crate) fn parse_raw_row_meta(raw: &str) -> row_meta::RowMeta {
    let Ok(fields) = serde_json::from_str::<RawRowMetaFields<'_>>(raw) else {
        return row_meta::RowMeta::default();
    };
    row_meta::RowMeta {
        last_activity: raw_as_u64(fields.last_activity),
        chat_id: raw_as_str(fields.chat_id).map(Cow::into_owned),
        session_id: raw_as_str(fields.session_id).map(Cow::into_owned),
        origin: raw_as_str(fields.origin).map(Cow::into_owned),
        state: raw_as_str(fields.state).map(Cow::into_owned),
    }
}

pub(crate) fn parse_unknown_op_meta(raw: &str) -> UnknownOpMeta<'_> {
    match serde_json::from_str::<UnknownOpFields<'_>>(raw) {
        Ok(fields) => UnknownOpMeta {
            seq: raw_as_u64(fields.seq),
            chat_id: raw_as_str(fields.chat_id),
            origin: raw_as_str(fields.origin),
        },
        Err(_) => UnknownOpMeta { seq: None, chat_id: None, origin: None },
    }
}

/// Decodes a serializable row into a typed [`Summary`] reusing a single byte scratch buffer,
/// avoiding intermediate `serde_json::Value` DOM allocation.
pub(crate) fn summary_list_key(summary: &Summary) -> ListKey {
    ListKey {
        last_activity: summary.last_activity,
        chat_id: summary.chat_id.clone(),
        origin: summary.origin.clone(),
        past: false,
    }
}

pub(crate) fn decode_summary_with_buf<T: Serialize>(row: &T, buf: &mut Vec<u8>) -> Option<Summary> {
    buf.clear();
    serde_json::to_writer(&mut *buf, row).ok()?;
    serde_json::from_slice(buf).ok()
}

/// Filters a page's rows (and optional parallel decoded summaries) against delta-changed keys
/// and removed origins without converting rows to `serde_json::Value`.
pub(crate) fn filter_page_rows<T: Serialize>(
    rows: &mut Vec<T>,
    summaries: &mut Vec<Option<Summary>>,
    changed_keys: &HashSet<(String, String)>,
    removed_origins: &HashSet<String>,
) {
    let mut idx = 0usize;
    let track_summaries = summaries.len() == rows.len() && !summaries.is_empty();
    let mut kept_indices =
        if track_summaries { Vec::with_capacity(rows.len()) } else { Vec::new() };
    rows.retain(|row| {
        let cur = idx;
        idx = idx.saturating_add(1);
        let keep = if let Some(s) = summaries.get(cur).and_then(Option::as_ref) {
            !changed_keys.contains(&(s.origin.clone(), s.chat_id.clone()))
                && !removed_origins.contains(s.origin.as_str())
        } else if let Some(meta) = row_meta::extract_row_meta(row) {
            let origin = meta.origin();
            let changed = meta
                .chat_id()
                .is_some_and(|key| changed_keys.contains(&(origin.to_owned(), key.to_owned())));
            !changed && !removed_origins.contains(origin)
        } else {
            true
        };
        if keep && track_summaries {
            kept_indices.push(cur);
        }
        keep
    });
    if track_summaries {
        let mut old: Vec<Option<Option<Summary>>> =
            std::mem::take(summaries).into_iter().map(Some).collect();
        *summaries = kept_indices
            .into_iter()
            .filter_map(|i| old.get_mut(i).and_then(Option::take))
            .collect();
    }
}
