//! Zero-allocation exact JSON serialized byte-length helpers matching `serde_json::to_vec`.

use crate::folders::FolderRow;
use crate::text::TextRef;
use crate::{ForkOf, RowKey, Summary};

/// Extra bytes added by `serde_json` when escaping a single byte inside a JSON string.
#[inline]
const fn escape_extra(b: u8) -> usize {
    match b {
        b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => 1,
        0x00..=0x1f => 5,
        _ => 0,
    }
}

/// Returns `true` if any byte in `word` is `< 0x20`, `b'"'`, or `b'\\'`.
#[inline]
const fn word_needs_escape(word: u64) -> bool {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    const CTRL: u64 = LO.wrapping_mul(0x20);
    const QUOTE: u64 = LO.wrapping_mul(b'"' as u64);
    const SLASH: u64 = LO.wrapping_mul(b'\\' as u64);

    let has_ctrl = word.wrapping_sub(CTRL) & !word & HI;
    let xq = word ^ QUOTE;
    let has_quote = xq.wrapping_sub(LO) & !xq & HI;
    let xs = word ^ SLASH;
    let has_slash = xs.wrapping_sub(LO) & !xs & HI;
    (has_ctrl | has_quote | has_slash) != 0
}

/// Exact serialized JSON byte length of `s` (including enclosing quotes), matching `serde_json::to_vec(&s)`.
pub(crate) fn json_str_len(s: &str) -> usize {
    let bytes = s.as_bytes();
    let mut extra = 0usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let word = u64::from_ne_bytes(arr);
            if word_needs_escape(word) {
                for &b in chunk {
                    extra = extra.saturating_add(escape_extra(b));
                }
            }
        }
    }
    for &b in chunks.remainder() {
        extra = extra.saturating_add(escape_extra(b));
    }
    bytes.len().saturating_add(2).saturating_add(extra)
}

/// Exact decimal digit length of `n`.
#[inline]
pub(crate) fn u64_dec_len(n: u64) -> usize {
    if n == 0 { 1 } else { usize::try_from(n.ilog10()).unwrap_or(0).saturating_add(1) }
}

/// Exact decimal digit length of `n`.
#[inline]
pub(crate) fn u32_dec_len(n: u32) -> usize {
    if n == 0 { 1 } else { usize::try_from(n.ilog10()).unwrap_or(0).saturating_add(1) }
}

#[inline]
pub(crate) const fn bool_json_len(b: bool) -> usize {
    if b { 4 } else { 5 }
}

#[inline]
pub(crate) fn opt_str_json_len(s: Option<&str>) -> usize {
    match s {
        Some(value) => json_str_len(value),
        None => 4,
    }
}

/// Exact JSON serialized length of [`RowKey`]: `{"origin":...,"chatId":...}`.
#[inline]
pub(crate) fn row_key_json_len(key: &RowKey) -> usize {
    const BASE: usize = br#"{"origin":,"chatId":}"#.len();
    let RowKey { origin, chat_id } = key;
    BASE.saturating_add(json_str_len(origin)).saturating_add(json_str_len(chat_id))
}

/// Exact JSON serialized length of [`ForkOf`]: `{"origin":...,"chatId":...,"seq":...}`.
#[inline]
pub(crate) fn fork_of_json_len(fork: &ForkOf) -> usize {
    const BASE: usize = br#"{"origin":,"chatId":,"seq":}"#.len();
    let ForkOf { key: RowKey { origin, chat_id }, seq } = fork;
    BASE.saturating_add(json_str_len(origin))
        .saturating_add(json_str_len(chat_id))
        .saturating_add(u64_dec_len(*seq))
}

/// Exact JSON serialized length of [`TextRef`].
pub(crate) fn text_ref_json_len(text_ref: TextRef<'_>) -> usize {
    const BASE: usize =
        br#"{"title":,"harness":,"state":,"lastActivity":,"unread":,"workspace":,"pinned":,"peerForm":,"extra":}"#
            .len();
    const ARCHIVED: usize = br#","archived":true"#.len();

    let TextRef {
        title,
        harness,
        state,
        last_activity,
        unread,
        workspace,
        pinned,
        archived,
        peer_form,
        extra,
    } = text_ref;

    let mut len = BASE
        .saturating_add(json_str_len(title))
        .saturating_add(json_str_len(harness))
        .saturating_add(json_str_len(state))
        .saturating_add(u64_dec_len(last_activity))
        .saturating_add(u32_dec_len(unread))
        .saturating_add(opt_str_json_len(workspace.as_deref()))
        .saturating_add(bool_json_len(pinned))
        .saturating_add(peer_form.as_ref().map_or(4, |value| value.get().len()))
        .saturating_add(extra.get().len());
    if archived {
        len = len.saturating_add(ARCHIVED);
    }
    len
}

/// Exact JSON serialized length of [`Summary`].
pub(crate) fn summary_json_len(summary: &Summary) -> usize {
    const BASE: usize =
        br#"{"chatId":,"title":,"harness":,"state":,"lastActivity":,"unread":,"workspace":,"origin":,"pinned":,"extra":}"#
            .len();
    const ARCHIVED: usize = br#","archived":true"#.len();
    const PEER_FORM_KEY: usize = br#","peerForm":"#.len();
    const PARENT_KEY: usize = br#","parent":"#.len();
    const FORK_OF_KEY: usize = br#","forkOf":"#.len();
    const FOLDER_KEY: usize = br#","folder":"#.len();

    let Summary {
        chat_id,
        title,
        harness,
        state,
        last_activity,
        unread,
        workspace,
        origin,
        pinned,
        archived,
        peer_form,
        parent,
        fork_of,
        folder,
        extra,
    } = summary;

    let mut len = BASE
        .saturating_add(json_str_len(chat_id))
        .saturating_add(json_str_len(title))
        .saturating_add(json_str_len(harness))
        .saturating_add(json_str_len(state))
        .saturating_add(u64_dec_len(*last_activity))
        .saturating_add(u32_dec_len(*unread))
        .saturating_add(opt_str_json_len(workspace.as_deref()))
        .saturating_add(json_str_len(origin))
        .saturating_add(bool_json_len(*pinned))
        .saturating_add(extra.get().len());
    if *archived {
        len = len.saturating_add(ARCHIVED);
    }
    if let Some(peer_form) = peer_form {
        len = len.saturating_add(PEER_FORM_KEY).saturating_add(peer_form.get().len());
    }
    if let Some(parent) = parent {
        len = len.saturating_add(PARENT_KEY).saturating_add(row_key_json_len(parent));
    }
    if let Some(fork_of) = fork_of {
        len = len.saturating_add(FORK_OF_KEY).saturating_add(fork_of_json_len(fork_of));
    }
    if let Some(folder) = folder {
        len = len.saturating_add(FOLDER_KEY).saturating_add(json_str_len(folder));
    }
    len
}

/// Exact JSON serialized length of [`FolderRow`].
pub(crate) fn folder_row_json_len(row: &FolderRow) -> usize {
    const BASE: usize = br#"{"origin":,"folder":,"newest":,"at":,"count":}"#.len();
    let FolderRow { origin, folder, newest, at, count } = row;
    BASE.saturating_add(json_str_len(origin))
        .saturating_add(json_str_len(folder))
        .saturating_add(row_key_json_len(newest))
        .saturating_add(u64_dec_len(*at))
        .saturating_add(u32_dec_len(*count))
}
