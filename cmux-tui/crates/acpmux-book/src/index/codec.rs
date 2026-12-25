//! Raw length-prefixed keys and bounded, extensible text JSON. No opaque parse.
use super::{
    ForkOf, IndexRecord, MAX_INDEX_RECORD_BYTES, MarkRecord, MirrorMark, OriginRecord, OriginState,
    RowKey, Summary,
};
use serde_json::value::RawValue;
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

fn finish_frame(mut bytes: Vec<u8>) -> io::Result<Vec<u8>> {
    if bytes.len() > MAX_INDEX_RECORD_BYTES {
        return Err(invalid("oversize index record"));
    }
    let body_len = bytes.len().saturating_sub(8);
    let crc = bytes.get(8..).map(crc32fast::hash).unwrap_or(0);
    if let Some(head) = bytes.get_mut(..4) {
        head.copy_from_slice(&(body_len as u32).to_le_bytes());
    }
    if let Some(crc_slot) = bytes.get_mut(4..8) {
        crc_slot.copy_from_slice(&crc.to_le_bytes());
    }
    Ok(bytes)
}

pub(super) fn encode(record: &IndexRecord) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(256);
    bytes.extend_from_slice(&[0u8; 8]);
    bytes.extend_from_slice(&record.seq.to_le_bytes());
    bytes.push(u8::from(record.gone));
    key_parts(&mut bytes, &record.origin, &record.chat_id)?;
    if !record.gone {
        let s = &record.summary;
        s.validate()?;
        bytes.push(
            u8::from(s.parent.is_some())
                | (u8::from(s.fork_of.is_some()) << 1)
                | (u8::from(s.folder.is_some()) << 2),
        );
        if let Some(parent) = &s.parent {
            key(&mut bytes, parent)?;
        }
        if let Some(fork) = &s.fork_of {
            key(&mut bytes, &fork.key)?;
            bytes.extend_from_slice(&fork.seq.to_le_bytes());
        }
        if let Some(folder) = &s.folder {
            string(&mut bytes, folder)?;
        }
        serde_json::to_writer(&mut bytes, &text(s)).map_err(io::Error::other)?;
    }
    finish_frame(bytes)
}

fn take_string(input: &mut &[u8], limit: usize) -> io::Result<String> {
    let mut len = [0; 2];
    input.read_exact(&mut len)?;
    let len = usize::from(u16::from_le_bytes(len));
    if len > limit {
        return Err(invalid("oversize key"));
    }
    let value = input.get(..len).ok_or_else(|| invalid("short key"))?;
    let value = std::str::from_utf8(value)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?
        .to_owned();
    *input = input.get(len..).ok_or_else(|| invalid("short key"))?;
    Ok(value)
}

fn take_key(input: &mut &[u8]) -> io::Result<RowKey> {
    Ok(RowKey::new(take_string(input, 256)?, take_string(input, 256)?))
}

pub(super) enum LogRecord {
    Row(Box<IndexRecord>),
    Origin(OriginRecord),
    Mark(MarkRecord),
}

pub(super) fn decode(mut input: &[u8]) -> io::Result<LogRecord> {
    let mut seq = [0; 8];
    input.read_exact(&mut seq)?;
    let seq = u64::from_le_bytes(seq);
    let mut tag = [0];
    input.read_exact(&mut tag)?;
    if tag == [3] {
        return decode_mark(seq, input).map(LogRecord::Mark);
    }
    if tag == [2] {
        let id = take_string(&mut input, 256)?;
        let mut state = [0];
        input.read_exact(&mut state)?;
        let state = match state {
            [0] => OriginState::Connected,
            [1] => OriginState::Down,
            [2] => OriginState::Stale,
            [3] => OriginState::Removed,
            _ => return Err(invalid("origin state")),
        };
        let mut since = [0; 8];
        input.read_exact(&mut since)?;
        let mut extra = None;
        let mut has_extra = [0];
        input.read_exact(&mut has_extra)?;
        if has_extra == [1] {
            let mut len = [0; 2];
            input.read_exact(&mut len)?;
            let len = usize::from(u16::from_le_bytes(len));
            if len > 512 {
                return Err(invalid("origin extra"));
            }
            let bytes = input.get(..len).ok_or_else(|| invalid("origin extra"))?;
            extra = Some(
                RawValue::from_string(
                    std::str::from_utf8(bytes)
                        .map_err(|_| invalid("origin extra utf8"))?
                        .to_owned(),
                )
                .map_err(|_| invalid("origin extra json"))?,
            );
            input = input.get(len..).ok_or_else(|| invalid("origin extra"))?;
        } else if has_extra != [0] {
            return Err(invalid("origin extra flag"));
        }
        if !input.is_empty() {
            return Err(invalid("origin trailing bytes"));
        }
        return Ok(LogRecord::Origin(OriginRecord {
            seq,
            id,
            state,
            since: u64::from_le_bytes(since),
            extra,
        }));
    }
    let gone = match tag {
        [0] => false,
        [1] => true,
        _ => return Err(invalid("record kind")),
    };
    let origin = take_string(&mut input, 256)?;
    let chat_id = take_string(&mut input, 256)?;
    let mut summary = Summary::new(chat_id.clone());
    summary.origin = origin.clone();
    if !gone {
        input.read_exact(&mut tag)?;
        let flags = tag.first().copied().unwrap_or_default();
        if flags & !7 != 0 {
            return Err(invalid("record fields"));
        }
        if flags & 1 != 0 {
            summary.parent = Some(take_key(&mut input)?);
        }
        if flags & 2 != 0 {
            let key = take_key(&mut input)?;
            let mut seq = [0; 8];
            input.read_exact(&mut seq)?;
            summary.fork_of = Some(ForkOf { key, seq: u64::from_le_bytes(seq) });
        }
        if flags & 4 != 0 {
            summary.folder = Some(take_string(&mut input, 1024)?);
        }
        if input.len() > super::MAX_SUMMARY_BYTES {
            return Err(invalid("oversize text"));
        }
        let text: Text = serde_json::from_slice(input)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
        summary.title = text.title;
        summary.harness = text.harness;
        summary.state = text.state;
        summary.last_activity = text.last_activity;
        summary.unread = text.unread;
        summary.workspace = text.workspace;
        summary.pinned = text.pinned;
        summary.archived = text.archived;
        summary.peer_form = text.peer_form;
        summary.extra = text.extra;
        summary.validate()?;
    } else if !input.is_empty() {
        return Err(invalid("gone trailing bytes"));
    }
    Ok(LogRecord::Row(Box::new(IndexRecord { seq, chat_id, origin, summary, gone })))
}

pub(super) fn read_any(reader: &mut impl Read) -> io::Result<Option<(LogRecord, usize)>> {
    let mut header = [0; 8];
    let read = reader.read(&mut header)?;
    if read == 0 {
        return Ok(None);
    }
    reader.read_exact(header.get_mut(read..).ok_or_else(|| invalid("record header"))?)?;
    let len = u32::from_le_bytes(
        header.get(..4).ok_or_else(|| invalid("length"))?.try_into().map_err(io::Error::other)?,
    ) as usize;
    let crc = u32::from_le_bytes(
        header.get(4..).ok_or_else(|| invalid("crc"))?.try_into().map_err(io::Error::other)?,
    );
    if len > MAX_INDEX_RECORD_BYTES - 8 {
        return Err(invalid("record length"));
    }
    let mut body = vec![0; len];
    reader.read_exact(&mut body)?;
    if crc32fast::hash(&body) != crc {
        return Err(invalid("record crc"));
    }
    Ok(Some((decode(&body)?, len + 8)))
}

pub(super) fn read(reader: &mut impl Read) -> io::Result<Option<(IndexRecord, usize)>> {
    match read_any(reader)? {
        Some((LogRecord::Row(record), len)) => Ok(Some((*record, len))),
        Some((LogRecord::Origin(_), _)) => Err(invalid("origin record in snapshot")),
        Some((LogRecord::Mark(_), _)) => Err(invalid("mark record in snapshot")),
        None => Ok(None),
    }
}

/// `seq u64 | 3 | origin (u16 length) | on u8`, then for an on mark
/// `cursor u64 | edition u32 | whole u8`. With the 8-byte frame an on mark is
/// 33 bytes plus the origin's length, an off mark 20 plus the origin's.
pub(super) fn encode_mark(record: &MarkRecord) -> io::Result<Vec<u8>> {
    if record.origin.is_empty() || record.origin.len() > 256 {
        return Err(invalid("mark origin"));
    }
    let mut bytes = Vec::with_capacity(40 + record.origin.len());
    bytes.extend_from_slice(&[0u8; 8]);
    bytes.extend_from_slice(&record.seq.to_le_bytes());
    bytes.push(3);
    string(&mut bytes, &record.origin)?;
    match record.mark {
        Some(mark) => {
            bytes.push(1);
            bytes.extend_from_slice(&mark.cursor.to_le_bytes());
            bytes.extend_from_slice(&mark.edition.to_le_bytes());
            bytes.push(u8::from(mark.whole));
        }
        None => bytes.push(0),
    }
    finish_frame(bytes)
}

fn decode_mark(seq: u64, mut input: &[u8]) -> io::Result<MarkRecord> {
    let origin = take_string(&mut input, 256)?;
    if origin.is_empty() {
        return Err(invalid("mark origin"));
    }
    let mut on = [0];
    input.read_exact(&mut on)?;
    let mark = match on {
        [0] => None,
        [1] => {
            let mut cursor = [0; 8];
            input.read_exact(&mut cursor)?;
            let mut edition = [0; 4];
            input.read_exact(&mut edition)?;
            let mut whole = [0];
            input.read_exact(&mut whole)?;
            let whole = match whole {
                [0] => false,
                [1] => true,
                _ => return Err(invalid("mark whole flag")),
            };
            Some(MirrorMark {
                cursor: u64::from_le_bytes(cursor),
                edition: u32::from_le_bytes(edition),
                whole,
            })
        }
        _ => return Err(invalid("mark flag")),
    };
    if !input.is_empty() {
        return Err(invalid("mark trailing bytes"));
    }
    Ok(MarkRecord { seq, origin, mark })
}

pub(super) fn encode_origin(seq: u64, record: &OriginRecord) -> io::Result<Vec<u8>> {
    if record.id.len() > 256 {
        return Err(invalid("origin id"));
    }
    let extra_len = record.extra.as_ref().map_or(0, |e| e.get().len() + 2);
    let mut bytes = Vec::with_capacity(32 + record.id.len() + extra_len);
    bytes.extend_from_slice(&[0u8; 8]);
    bytes.extend_from_slice(&seq.to_le_bytes());
    bytes.push(2);
    string(&mut bytes, &record.id)?;
    bytes.push(match record.state {
        OriginState::Connected => 0,
        OriginState::Down => 1,
        OriginState::Stale => 2,
        OriginState::Removed => 3,
    });
    bytes.extend_from_slice(&record.since.to_le_bytes());
    if let Some(extra) = &record.extra {
        let raw = extra.get().as_bytes();
        if raw.len() > 512 || std::str::from_utf8(raw).is_err() {
            return Err(invalid("origin extra"));
        }
        bytes.push(1);
        bytes.extend_from_slice(&(raw.len() as u16).to_le_bytes());
        bytes.extend_from_slice(raw);
    } else {
        bytes.push(0);
    }
    if bytes.len() > MAX_INDEX_RECORD_BYTES {
        return Err(invalid("oversize origin record"));
    }
    finish_frame(bytes)
}

pub(super) fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
#[path = "codec_tests.rs"]
mod tests;
