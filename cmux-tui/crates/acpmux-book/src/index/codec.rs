//! Raw length-prefixed keys and bounded, extensible text JSON. No opaque parse.
use super::{
    ForkOf, IndexRecord, MAX_INDEX_RECORD_BYTES, MarkRecord, MirrorMark, OriginRecord, OriginState,
    RowKey, Summary,
};
use serde::Deserialize;
use serde::de::{self, Deserializer, Visitor};
use serde_json::value::RawValue;
use std::fmt;
use std::io::{self, Read};

pub(crate) use acpmux_list_types::text::{Text, text};

fn string(out: &mut Vec<u8>, value: &str) -> io::Result<()> {
    let len = u16::try_from(value.len()).map_err(io::Error::other)?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(value.as_bytes());
    Ok(())
}

fn key_parts(out: &mut Vec<u8>, origin: &str, chat_id: &str) -> io::Result<()> {
    if origin.len() > 256 || chat_id.len() > 256 {
        RowKey::new(origin, chat_id).validate()?;
    }
    string(out, origin)?;
    string(out, chat_id)
}

fn key(out: &mut Vec<u8>, value: &RowKey) -> io::Result<()> {
    value.validate()?;
    string(out, &value.origin)?;
    string(out, &value.chat_id)
}

fn finish_frame_from(bytes: &mut Vec<u8>, start: usize) -> io::Result<()> {
    let frame_len = bytes.len().saturating_sub(start);
    if frame_len > MAX_INDEX_RECORD_BYTES {
        bytes.truncate(start);
        return Err(invalid("oversize index record"));
    }
    let body_len = frame_len.saturating_sub(8);
    let body_len_u32 = u32::try_from(body_len).map_err(|_| {
        bytes.truncate(start);
        invalid("oversize index record")
    })?;
    let body_start = start.saturating_add(8);
    let crc = bytes.get(body_start..).map(crc32fast::hash).unwrap_or(0);
    if let Some(head) = bytes.get_mut(start..start.saturating_add(4)) {
        head.copy_from_slice(&body_len_u32.to_le_bytes());
    }
    if let Some(crc_slot) = bytes.get_mut(start.saturating_add(4)..body_start) {
        crc_slot.copy_from_slice(&crc.to_le_bytes());
    }
    Ok(())
}

/// Appends one framed row record directly into `out` without cloning `Summary`, `origin`, or
/// `chat_id`. Pass `summary = Some(s)` for a live row (`gone = false`) or `None` for a tombstone.
pub(super) fn encode_row_into(
    seq: u64,
    origin: &str,
    chat_id: &str,
    summary: Option<&Summary>,
    out: &mut Vec<u8>,
) -> io::Result<()> {
    let start = out.len();
    let res = (|| -> io::Result<()> {
        out.extend_from_slice(&[0u8; 8]);
        out.extend_from_slice(&seq.to_le_bytes());
        out.push(u8::from(summary.is_none()));
        key_parts(out, origin, chat_id)?;
        if let Some(s) = summary {
            s.validate()?;
            out.push(
                u8::from(s.parent.is_some())
                    | (u8::from(s.fork_of.is_some()) << 1)
                    | (u8::from(s.folder.is_some()) << 2),
            );
            if let Some(parent) = &s.parent {
                key(out, parent)?;
            }
            if let Some(fork) = &s.fork_of {
                key(out, &fork.key)?;
                out.extend_from_slice(&fork.seq.to_le_bytes());
            }
            if let Some(folder) = &s.folder {
                string(out, folder)?;
            }
            serde_json::to_writer(&mut *out, &text(s)).map_err(io::Error::other)?;
        }
        finish_frame_from(out, start)
    })();
    if res.is_err() {
        out.truncate(start);
    }
    res
}

#[cfg(test)]
pub(super) fn encode(record: &IndexRecord) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(256);
    encode_row_into(
        record.seq,
        &record.origin,
        &record.chat_id,
        (!record.gone).then_some(&record.summary),
        &mut bytes,
    )?;
    Ok(bytes)
}

fn take_str<'a>(input: &mut &'a [u8], limit: usize) -> io::Result<&'a str> {
    let len_bytes = input.get(..2).ok_or_else(|| invalid("short key"))?;
    let len_arr: [u8; 2] = len_bytes.try_into().map_err(|_| invalid("short key"))?;
    let len = usize::from(u16::from_le_bytes(len_arr));
    if len > limit {
        return Err(invalid("oversize key"));
    }
    let end = len.saturating_add(2);
    let value = input.get(2..end).ok_or_else(|| invalid("short key"))?;
    let value = std::str::from_utf8(value)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    *input = input.get(end..).ok_or_else(|| invalid("short key"))?;
    Ok(value)
}

fn take_string(input: &mut &[u8], limit: usize) -> io::Result<String> {
    take_str(input, limit).map(str::to_owned)
}

fn skip_key(input: &mut &[u8]) -> io::Result<()> {
    let _ = take_str(input, 256)?;
    let _ = take_str(input, 256)?;
    Ok(())
}

fn take_key(input: &mut &[u8]) -> io::Result<RowKey> {
    Ok(RowKey::new(take_string(input, 256)?, take_string(input, 256)?))
}

fn take_u64_le(input: &mut &[u8]) -> io::Result<u64> {
    let head = input.get(..8).ok_or_else(|| invalid("short u64"))?;
    let arr: [u8; 8] = head.try_into().map_err(|_| invalid("short u64"))?;
    *input = input.get(8..).ok_or_else(|| invalid("short u64"))?;
    Ok(u64::from_le_bytes(arr))
}

fn take_u8(input: &mut &[u8]) -> io::Result<u8> {
    let first = *input.first().ok_or_else(|| invalid("short u8"))?;
    *input = input.get(1..).ok_or_else(|| invalid("short u8"))?;
    Ok(first)
}

/// Decodes the live-row tail (`flags`, optional `parent`/`fork_of`/`folder`, and JSON `Text`) into
/// a validated [`Summary`], moving `origin` and `chat_id` directly with zero extra clones or
/// throwaway `Summary::new` allocations.
fn decode_live_summary(mut input: &[u8], origin: String, chat_id: String) -> io::Result<Summary> {
    let flags = take_u8(&mut input)?;
    if flags & !7 != 0 {
        return Err(invalid("record fields"));
    }
    let parent = if flags & 1 != 0 { Some(take_key(&mut input)?) } else { None };
    let fork_of = if flags & 2 != 0 {
        let key = take_key(&mut input)?;
        let seq = take_u64_le(&mut input)?;
        Some(ForkOf { key, seq })
    } else {
        None
    };
    let folder = if flags & 4 != 0 { Some(take_string(&mut input, 1024)?) } else { None };
    if input.len() > super::MAX_SUMMARY_BYTES {
        return Err(invalid("oversize text"));
    }
    let text: Text = serde_json::from_slice(input)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let summary = Summary {
        chat_id,
        title: text.title,
        harness: text.harness,
        state: text.state,
        last_activity: text.last_activity,
        unread: text.unread,
        workspace: text.workspace,
        origin,
        pinned: text.pinned,
        archived: text.archived,
        peer_form: text.peer_form,
        parent,
        fork_of,
        folder,
        extra: text.extra,
    };
    summary.validate()?;
    Ok(summary)
}

pub(super) enum LogRecord {
    Row(Box<IndexRecord>),
    Origin(OriginRecord),
    Mark(MarkRecord),
}

pub(super) fn decode(mut input: &[u8]) -> io::Result<LogRecord> {
    let seq = take_u64_le(&mut input)?;
    let tag = take_u8(&mut input)?;
    if tag == 3 {
        return decode_mark(seq, input).map(LogRecord::Mark);
    }
    if tag == 2 {
        let id = take_string(&mut input, 256)?;
        let state = match take_u8(&mut input)? {
            0 => OriginState::Connected,
            1 => OriginState::Down,
            2 => OriginState::Stale,
            3 => OriginState::Removed,
            _ => return Err(invalid("origin state")),
        };
        let since = take_u64_le(&mut input)?;
        let mut extra = None;
        let has_extra = take_u8(&mut input)?;
        if has_extra == 1 {
            let text = take_string(&mut input, 512)?;
            extra = Some(RawValue::from_string(text).map_err(|_| invalid("origin extra json"))?);
        } else if has_extra != 0 {
            return Err(invalid("origin extra flag"));
        }
        if !input.is_empty() {
            return Err(invalid("origin trailing bytes"));
        }
        return Ok(LogRecord::Origin(OriginRecord { seq, id, state, since, extra }));
    }
    let gone = match tag {
        0 => false,
        1 => true,
        _ => return Err(invalid("record kind")),
    };
    let origin = take_string(&mut input, 256)?;
    let chat_id = take_string(&mut input, 256)?;
    let summary = if !gone {
        decode_live_summary(input, origin.clone(), chat_id.clone())?
    } else {
        if !input.is_empty() {
            return Err(invalid("gone trailing bytes"));
        }
        let mut summary = Summary::new(chat_id.clone());
        summary.origin = origin.clone();
        summary
    };
    Ok(LogRecord::Row(Box::new(IndexRecord { seq, chat_id, origin, summary, gone })))
}

fn parse_frame_header(header: [u8; 8]) -> io::Result<(usize, u32)> {
    let len = u32::from_le_bytes([header[0], header[1], header[2], header[3]]) as usize;
    let crc = u32::from_le_bytes([header[4], header[5], header[6], header[7]]);
    if len > MAX_INDEX_RECORD_BYTES - 8 {
        return Err(invalid("record length"));
    }
    Ok((len, crc))
}

/// Reads one framed record from `reader` reusing `scratch` to avoid per-record heap allocations.
pub(super) fn read_any_into(
    reader: &mut impl Read,
    scratch: &mut Vec<u8>,
) -> io::Result<Option<(LogRecord, usize)>> {
    let mut header = [0; 8];
    let read = reader.read(&mut header)?;
    if read == 0 {
        return Ok(None);
    }
    reader.read_exact(header.get_mut(read..).ok_or_else(|| invalid("record header"))?)?;
    let (len, crc) = parse_frame_header(header)?;
    scratch.resize(len, 0);
    reader.read_exact(scratch)?;
    if crc32fast::hash(scratch) != crc {
        return Err(invalid("record crc"));
    }
    Ok(Some((decode(scratch)?, len.saturating_add(8))))
}

#[cfg(test)]
pub(super) fn read_any(reader: &mut impl Read) -> io::Result<Option<(LogRecord, usize)>> {
    let mut scratch = Vec::new();
    read_any_into(reader, &mut scratch)
}

#[cfg(test)]
pub(super) fn read(reader: &mut impl Read) -> io::Result<Option<(IndexRecord, usize)>> {
    match read_any(reader)? {
        Some((LogRecord::Row(record), len)) => Ok(Some((*record, len))),
        Some((LogRecord::Origin(_), _)) => Err(invalid("origin record in snapshot")),
        Some((LogRecord::Mark(_), _)) => Err(invalid("mark record in snapshot")),
        None => Ok(None),
    }
}

/// Zero-copy slice reader for in-memory framed record buffers (e.g. snapshot origins section).
pub(super) fn read_any_slice(input: &mut &[u8]) -> io::Result<Option<(LogRecord, usize)>> {
    if input.is_empty() {
        return Ok(None);
    }
    let header_bytes = input.get(..8).ok_or_else(|| invalid("record header"))?;
    let header: [u8; 8] = header_bytes.try_into().map_err(|_| invalid("record header"))?;
    let (len, crc) = parse_frame_header(header)?;
    let frame_len = len.saturating_add(8);
    let body = input.get(8..frame_len).ok_or_else(|| invalid("short record body"))?;
    if crc32fast::hash(body) != crc {
        return Err(invalid("record crc"));
    }
    *input = input.get(frame_len..).ok_or_else(|| invalid("short record body"))?;
    Ok(Some((decode(body)?, frame_len)))
}

/// Validates and decodes one snapshot record frame directly from a borrowed slice, moving `origin`
/// and `chat_id` into [`Summary`] with zero buffer copy, zero `Box<IndexRecord>`, and zero clones.
pub(super) fn decode_snapshot_summary_slice(
    frame_body: &[u8],
    expected_seq: u64,
) -> io::Result<Option<Summary>> {
    let header_bytes = frame_body.get(..8).ok_or_else(|| invalid("record header"))?;
    let header: [u8; 8] = header_bytes.try_into().map_err(|_| invalid("record header"))?;
    let (len, crc) = parse_frame_header(header)?;
    if len.saturating_add(8) != frame_body.len() {
        return Err(invalid("record length"));
    }
    let mut body = frame_body.get(8..).ok_or_else(|| invalid("record body"))?;
    if crc32fast::hash(body) != crc {
        return Err(invalid("record crc"));
    }
    let seq = take_u64_le(&mut body)?;
    let tag = take_u8(&mut body)?;
    if seq != expected_seq || tag != 0 {
        return Ok(None);
    }
    let origin = take_string(&mut body, 256)?;
    let chat_id = take_string(&mut body, 256)?;
    decode_live_summary(body, origin, chat_id).map(Some)
}

/// Zero-alloc validator for JSON string fields in [`TextSeekProbe`], accepting both borrowed and
/// escaped JSON strings via `Visitor::visit_str`.
struct ValidJsonStr;

impl<'de> Deserialize<'de> for ValidJsonStr {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StrVisitor;
        impl Visitor<'_> for StrVisitor {
            type Value = ValidJsonStr;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a string")
            }
            fn visit_str<E: de::Error>(self, _v: &str) -> Result<Self::Value, E> {
                Ok(ValidJsonStr)
            }
        }
        deserializer.deserialize_str(StrVisitor)
    }
}

/// Borrowed mirror of [`Text`] used by [`read_snapshot_sort_key_slice`] to validate the JSON text
/// payload and extract `last_activity` with zero heap allocations.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
struct TextSeekProbe<'a> {
    title: ValidJsonStr,
    harness: ValidJsonStr,
    state: ValidJsonStr,
    last_activity: u64,
    unread: u32,
    workspace: Option<ValidJsonStr>,
    pinned: bool,
    #[serde(default)]
    archived: bool,
    #[serde(default, borrow)]
    peer_form: Option<&'a RawValue>,
    #[serde(borrow)]
    extra: &'a RawValue,
}

/// Validates a snapshot record frame directly from a borrowed slice and returns its sort key
/// components `(last_activity, origin, chat_id)` with zero heap allocations on normal records.
///
/// Near the 2 KiB `MAX_SUMMARY_BYTES` edge (where an omitted legacy `"peerForm"` field could cause
/// re-encoded `text_len` to differ slightly from raw JSON length), delegates to
/// [`decode_snapshot_summary_slice`] for exact parity with [`Summary::validate`].
pub(super) fn read_snapshot_sort_key_slice(
    frame_body: &[u8],
    expected_seq: u64,
) -> Option<(u64, &str, &str)> {
    let header_bytes = frame_body.get(..8)?;
    let header: [u8; 8] = header_bytes.try_into().ok()?;
    let (len, crc) = parse_frame_header(header).ok()?;
    if len.saturating_add(8) != frame_body.len() {
        return None;
    }
    let mut body = frame_body.get(8..)?;
    if crc32fast::hash(body) != crc {
        return None;
    }
    let seq = take_u64_le(&mut body).ok()?;
    let tag = take_u8(&mut body).ok()?;
    if seq != expected_seq || tag != 0 {
        return None;
    }
    let origin = take_str(&mut body, 256).ok()?;
    let chat_id = take_str(&mut body, 256).ok()?;
    let flags = take_u8(&mut body).ok()?;
    if flags & !7 != 0 {
        return None;
    }
    if flags & 1 != 0 {
        skip_key(&mut body).ok()?;
    }
    if flags & 2 != 0 {
        skip_key(&mut body).ok()?;
        let _ = take_u64_le(&mut body).ok()?;
    }
    if flags & 4 != 0 {
        let _ = take_str(&mut body, 1024).ok()?;
    }
    if body.len() > super::MAX_SUMMARY_BYTES {
        return None;
    }
    if body.len() > super::MAX_SUMMARY_BYTES.saturating_sub(32) {
        let summary = decode_snapshot_summary_slice(frame_body, expected_seq).ok()??;
        return Some((summary.last_activity, origin, chat_id));
    }
    let probe: TextSeekProbe<'_> = serde_json::from_slice(body).ok()?;
    Some((probe.last_activity, origin, chat_id))
}

/// `seq u64 | 3 | origin (u16 length) | on u8`, then for an on mark
/// `cursor u64 | edition u32 | whole u8`. With the 8-byte frame an on mark is
/// 33 bytes plus the origin's length, an off mark 20 plus the origin's.
pub(super) fn encode_mark_into(record: &MarkRecord, out: &mut Vec<u8>) -> io::Result<()> {
    if record.origin.is_empty() || record.origin.len() > 256 {
        return Err(invalid("mark origin"));
    }
    let start = out.len();
    let res = (|| -> io::Result<()> {
        out.extend_from_slice(&[0u8; 8]);
        out.extend_from_slice(&record.seq.to_le_bytes());
        out.push(3);
        string(out, &record.origin)?;
        match record.mark {
            Some(mark) => {
                out.push(1);
                out.extend_from_slice(&mark.cursor.to_le_bytes());
                out.extend_from_slice(&mark.edition.to_le_bytes());
                out.push(u8::from(mark.whole));
            }
            None => out.push(0),
        }
        finish_frame_from(out, start)
    })();
    if res.is_err() {
        out.truncate(start);
    }
    res
}

#[cfg(test)]
pub(super) fn encode_mark(record: &MarkRecord) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(40_usize.saturating_add(record.origin.len()));
    encode_mark_into(record, &mut bytes)?;
    Ok(bytes)
}

fn decode_mark(seq: u64, mut input: &[u8]) -> io::Result<MarkRecord> {
    let origin = take_string(&mut input, 256)?;
    if origin.is_empty() {
        return Err(invalid("mark origin"));
    }
    let mark = match take_u8(&mut input)? {
        0 => None,
        1 => {
            let cursor = take_u64_le(&mut input)?;
            let edition_bytes = input.get(..4).ok_or_else(|| invalid("mark edition"))?;
            let edition_arr: [u8; 4] =
                edition_bytes.try_into().map_err(|_| invalid("mark edition"))?;
            input = input.get(4..).ok_or_else(|| invalid("mark edition"))?;
            let edition = u32::from_le_bytes(edition_arr);
            let whole = match take_u8(&mut input)? {
                0 => false,
                1 => true,
                _ => return Err(invalid("mark whole flag")),
            };
            Some(MirrorMark { cursor, edition, whole })
        }
        _ => return Err(invalid("mark flag")),
    };
    if !input.is_empty() {
        return Err(invalid("mark trailing bytes"));
    }
    Ok(MarkRecord { seq, origin, mark })
}

pub(super) fn encode_origin_into(
    seq: u64,
    record: &OriginRecord,
    out: &mut Vec<u8>,
) -> io::Result<()> {
    if record.id.len() > 256 {
        return Err(invalid("origin id"));
    }
    let start = out.len();
    let res = (|| -> io::Result<()> {
        out.extend_from_slice(&[0u8; 8]);
        out.extend_from_slice(&seq.to_le_bytes());
        out.push(2);
        string(out, &record.id)?;
        out.push(match record.state {
            OriginState::Connected => 0,
            OriginState::Down => 1,
            OriginState::Stale => 2,
            OriginState::Removed => 3,
        });
        out.extend_from_slice(&record.since.to_le_bytes());
        if let Some(extra) = &record.extra {
            let raw = extra.get().as_bytes();
            if raw.len() > 512 || std::str::from_utf8(raw).is_err() {
                return Err(invalid("origin extra"));
            }
            out.push(1);
            let raw_len = u16::try_from(raw.len()).map_err(|_| invalid("origin extra"))?;
            out.extend_from_slice(&raw_len.to_le_bytes());
            out.extend_from_slice(raw);
        } else {
            out.push(0);
        }
        if out.len().saturating_sub(start) > MAX_INDEX_RECORD_BYTES {
            return Err(invalid("oversize origin record"));
        }
        finish_frame_from(out, start)
    })();
    if res.is_err() {
        out.truncate(start);
    }
    res
}

pub(super) fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
#[path = "codec_tests.rs"]
mod tests;
