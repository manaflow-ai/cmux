//! Clipboard sync (caps `clipboard.text` and `clipboard.media`): the `clipboard` control
//! message's parts, the sender that splits an item into them and paces them, and the receiver
//! that joins them, for the host and the viewer alike. No I/O; every time is the caller's clock.
//!
//! An item is a text, a PNG image or a list of files ([`ClipboardItem`]). A text travels as
//! itself; an image or files (only between peers that both list `clipboard.media`) travel as
//! base64 of the item's bytes ([`ClipboardItem::encode`]) in a message with a `kind`, so a
//! peer that knows only text never sees them.
//!
//! One control record must fit one sealed packet of the secure link (a Noise message is at
//! most 65535 bytes) and every record waits in the link's window of 128 unacknowledged
//! records, whose overflow ends the session. So an item travels in parts whose JSON-escaped
//! payload is at most [`MAX_PART_ENCODED`] bytes, at most one part per [`PART_INTERVAL_US`],
//! and a newer item drops the unsent parts of an older one. A text over
//! [`MAX_CLIPBOARD_TEXT`] bytes, or an image or files over [`MAX_CLIPBOARD_MEDIA`], is refused
//! whole and counted, never truncated.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;

/// Largest clipboard text, in UTF-8 bytes (1 MiB, the stream carrier's frame limit).
pub const MAX_CLIPBOARD_TEXT: usize = 1 << 20;
/// Largest image, or files together, in bytes (16 MiB: a Retina screenshot is 2 to 8 MiB; at
/// the part pace 16 MiB takes about 14 s).
pub const MAX_CLIPBOARD_MEDIA: usize = 16 << 20;
/// Most files in one copy.
pub const MAX_CLIPBOARD_FILES: usize = 64;
/// Longest file name, in UTF-8 bytes (the common file system limit).
pub const MAX_FILE_NAME: usize = 255;
/// Largest JSON-escaped payload in one part: with the rest of the message the record stays
/// near the size of a `cursor_shape` record, far under one link packet.
pub const MAX_PART_ENCODED: usize = 16 * 1024;
/// Least time between two parts of one sender (at most 1.6 MB/s of escaped text; at a
/// 300 ms round trip about 30 parts wait for their acknowledgement, a quarter of the window).
pub const PART_INTERVAL_US: u64 = 10_000;

/// The `kind` of a PNG image part.
pub const KIND_PNG: &str = "image/png";
/// The `kind` of a files part.
pub const KIND_FILES: &str = "files";

/// Largest encoded files item: the files' bytes and one header per file.
const MAX_FILES_ENCODED: usize =
    MAX_CLIPBOARD_MEDIA + MAX_CLIPBOARD_FILES * (2 + MAX_FILE_NAME + 8);
/// Largest base64 payload of a media item.
const MAX_MEDIA_PAYLOAD: usize = MAX_FILES_ENCODED.div_ceil(3) * 4;

/// One file of a copy: its name (no directory) and its bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ClipboardFile {
    pub name: String,
    pub data: Vec<u8>,
}

/// What a clipboard holds, as it travels.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ClipboardItem {
    Text(String),
    /// A PNG image's bytes.
    Png(Vec<u8>),
    /// Regular files, in the order copied (directories are not sent).
    Files(Vec<ClipboardFile>),
}

/// Why an item could not be encoded or decoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemError {
    TooLarge,
    Invalid,
}

impl ClipboardItem {
    /// The message's `kind`: `None` for a text.
    pub fn kind(&self) -> Option<&'static str> {
        match self {
            Self::Text(_) => None,
            Self::Png(_) => Some(KIND_PNG),
            Self::Files(_) => Some(KIND_FILES),
        }
    }

    /// Whether this item needs the `clipboard.media` cap.
    pub fn is_media(&self) -> bool {
        self.kind().is_some()
    }

    /// Bytes this item counts against its bound.
    pub fn size(&self) -> usize {
        match self {
            Self::Text(t) => t.len(),
            Self::Png(p) => p.len(),
            Self::Files(f) => f.iter().map(|f| f.data.len()).sum(),
        }
    }

    /// Whether the item is within its bound (text, or media and file count and names).
    pub fn check(&self) -> Result<(), ItemError> {
        match self {
            Self::Text(t) if t.len() > MAX_CLIPBOARD_TEXT => Err(ItemError::TooLarge),
            Self::Text(_) => Ok(()),
            Self::Png(p) if p.len() > MAX_CLIPBOARD_MEDIA => Err(ItemError::TooLarge),
            Self::Png(p) if p.is_empty() => Err(ItemError::Invalid),
            Self::Png(_) => Ok(()),
            Self::Files(files) => {
                if files.is_empty() || files.len() > MAX_CLIPBOARD_FILES {
                    return Err(if files.is_empty() {
                        ItemError::Invalid
                    } else {
                        ItemError::TooLarge
                    });
                }
                if self.size() > MAX_CLIPBOARD_MEDIA {
                    return Err(ItemError::TooLarge);
                }
                if files.iter().any(|f| !is_safe_file_name(&f.name)) {
                    return Err(ItemError::Invalid);
                }
                Ok(())
            }
        }
    }

    /// The bytes a media item travels as (before base64): a PNG as is; files as, per file, a
    /// big-endian u16 name length, the UTF-8 name, a big-endian u64 data length and the data.
    /// `None` for a text.
    pub fn encode(&self) -> Option<Vec<u8>> {
        match self {
            Self::Text(_) => None,
            Self::Png(p) => Some(p.clone()),
            Self::Files(files) => {
                let header_est = files.len().saturating_mul(64);
                let mut out = Vec::with_capacity(self.size().saturating_add(header_est));
                for f in files {
                    let name = f.name.as_bytes();
                    let name_len = u16::try_from(name.len()).unwrap_or(u16::MAX);
                    out.extend_from_slice(&name_len.to_be_bytes());
                    out.extend_from_slice(name);
                    let data_len = u64::try_from(f.data.len()).unwrap_or(u64::MAX);
                    out.extend_from_slice(&data_len.to_be_bytes());
                    out.extend_from_slice(&f.data);
                }
                Some(out)
            }
        }
    }

    /// The media item of `kind` from its bytes ([`Self::encode`]), checked against the bounds.
    /// Names are checked ([`safe_file_name`]) and a repeated name gets a ` 2`, ` 3` suffix.
    pub fn decode(kind: &str, bytes: Vec<u8>) -> Result<Self, ItemError> {
        let item = match kind {
            KIND_PNG => Self::Png(bytes),
            KIND_FILES => Self::Files(decode_files(&bytes)?),
            _ => return Err(ItemError::Invalid),
        };
        item.check()?;
        Ok(item)
    }
}

fn decode_files(mut bytes: &[u8]) -> Result<Vec<ClipboardFile>, ItemError> {
    fn take<'a>(bytes: &mut &'a [u8], n: usize) -> Result<&'a [u8], ItemError> {
        if bytes.len() < n {
            return Err(ItemError::Invalid);
        }
        let (head, rest) = bytes.split_at(n);
        *bytes = rest;
        Ok(head)
    }
    let mut files: Vec<ClipboardFile> = Vec::new();
    let mut total = 0usize;
    while !bytes.is_empty() {
        if files.len() == MAX_CLIPBOARD_FILES {
            return Err(ItemError::TooLarge);
        }
        let name_len =
            u16::from_be_bytes(take(&mut bytes, 2)?.try_into().map_err(|_| ItemError::Invalid)?);
        let name = std::str::from_utf8(take(&mut bytes, usize::from(name_len))?)
            .map_err(|_| ItemError::Invalid)?;
        let name = safe_file_name(name).ok_or(ItemError::Invalid)?;
        let len =
            u64::from_be_bytes(take(&mut bytes, 8)?.try_into().map_err(|_| ItemError::Invalid)?);
        let len = usize::try_from(len).map_err(|_| ItemError::TooLarge)?;
        total = total.saturating_add(len);
        if total > MAX_CLIPBOARD_MEDIA {
            return Err(ItemError::TooLarge);
        }
        let data = take(&mut bytes, len)?.to_vec();
        let name = unique_name(&files, name);
        files.push(ClipboardFile { name, data });
    }
    Ok(files)
}

/// `name` with ` 2`, ` 3`, ... before its extension until no file in `files` has it.
fn unique_name(files: &[ClipboardFile], name: String) -> String {
    if !files.iter().any(|f| f.name == name) {
        return name;
    }
    let (stem, ext) = name
        .rfind('.')
        .filter(|&i| i > 0)
        .and_then(|i| name.split_at_checked(i))
        .unwrap_or((name.as_str(), ""));
    (2..)
        .map(|n| format!("{stem} {n}{ext}"))
        .find(|candidate| {
            candidate.len() <= MAX_FILE_NAME && !files.iter().any(|f| &f.name == candidate)
        })
        .unwrap_or(name)
}

/// The name a received file may be written as, or `None` when it cannot be one: a single
/// path component (no `/`, `\`, NUL or other control character), not `.` or `..`, not empty,
/// at most [`MAX_FILE_NAME`] bytes. A sender sends only the last component of a path.
#[inline]
fn has_zero_byte(x: u64) -> bool {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    (x.wrapping_sub(LO) & !x & HI) != 0
}

#[inline]
fn is_safe_ascii_filename_bytes(bytes: &[u8]) -> Option<bool> {
    const HI: u64 = 0x8080_8080_8080_8080;
    const CTRL_SUB: u64 = 0x2020_2020_2020_2020;
    const SLASH: u64 = 0x2f2f_2f2f_2f2f_2f2f;
    const BACKSLASH: u64 = 0x5c5c_5c5c_5c5c_5c5c;
    const DEL: u64 = 0x7f7f_7f7f_7f7f_7f7f;

    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk else { continue };
        let w = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
        if (w & HI) != 0 {
            return None;
        }
        if ((w.wrapping_sub(CTRL_SUB) & HI) != 0)
            || has_zero_byte(w ^ DEL)
            || has_zero_byte(w ^ SLASH)
            || has_zero_byte(w ^ BACKSLASH)
        {
            return Some(false);
        }
    }
    for &b in chunks.remainder() {
        if b >= 0x80 {
            return None;
        }
        if b < 0x20 || b == 0x7f || b == b'/' || b == b'\\' {
            return Some(false);
        }
    }
    Some(true)
}

fn is_safe_file_name(name: &str) -> bool {
    if name.is_empty() || name.len() > MAX_FILE_NAME || name == "." || name == ".." {
        return false;
    }
    if let Some(ok) = is_safe_ascii_filename_bytes(name.as_bytes()) {
        return ok;
    }
    !name.chars().any(|c| c == '/' || c == '\\' || c.is_control())
}

pub fn safe_file_name(name: &str) -> Option<String> {
    is_safe_file_name(name).then(|| name.to_owned())
}

/// Which item to send from what a clipboard offers. Files first (a Finder copy also carries
/// the names as text and an icon as an image); then an image when the clipboard's first type
/// is one (a screenshot, Safari's Copy Image) or there is no text; then text (an editor or a
/// spreadsheet copy also carries a rendered image of the text, after it).
pub fn preferred(
    has_files: bool,
    has_image: bool,
    has_text: bool,
    image_first: bool,
) -> Option<PreferredKind> {
    if has_files {
        Some(PreferredKind::Files)
    } else if has_image && (image_first || !has_text) {
        Some(PreferredKind::Png)
    } else if has_text {
        Some(PreferredKind::Text)
    } else {
        None
    }
}

/// What [`preferred`] picked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreferredKind {
    Text,
    Png,
    Files,
}

/// One `clipboard` control message (`control::Control::Clipboard`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClipboardPart {
    pub seq: u64,
    /// The text, or a slice of the media item's base64.
    pub text: String,
    /// Byte offset of `text` in the whole payload; `None` for a whole payload in one part.
    pub offset: Option<u64>,
    /// Byte length of the whole payload; `None` for a whole payload in one part.
    pub total: Option<u64>,
    /// `None` for a text; [`KIND_PNG`] or [`KIND_FILES`] for media.
    pub kind: Option<String>,
}

/// What [`ClipboardSync::offer`] did with a local item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Offer {
    /// Queued as `seq`; its parts come out of [`ClipboardSync::next_part`].
    Queued(u64),
    /// The same item both sides already have (the peer's own item coming back): not sent.
    Unchanged,
    /// Over its bound: refused and counted in [`ClipboardSync::dropped`].
    TooLarge,
    /// An image or files to a peer without `clipboard.media`, or a malformed item: not sent.
    Unsupported,
}

/// Why a received part was dropped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartError {
    /// The whole item would pass its bound.
    TooLarge,
    /// A part that does not continue the item being joined, or an older `seq`.
    OutOfOrder,
    /// `offset` and `total` not both set, the parts pass `total`, a `kind` this side did not
    /// agree to, or a payload that does not decode.
    Invalid,
}

/// Counters of refused items and parts (both directions).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Dropped {
    /// Local items refused for size.
    pub local_too_large: u64,
    /// Received items refused for size.
    pub remote_too_large: u64,
    /// Received parts out of order or malformed.
    pub remote_invalid: u64,
}

struct Outgoing {
    seq: u64,
    kind: Option<&'static str>,
    payload: String,
    /// Bytes of `payload` already sent.
    sent: usize,
}

type JoinedPart = (u64, Option<String>, String);

struct Joining {
    seq: u64,
    kind: Option<String>,
    total: usize,
    payload: String,
}

/// One side's clipboard sync: what it sends and what it receives, and the item both sides
/// last agreed on, so an item set from the peer is not sent back (no echo).
#[derive(Default)]
pub struct ClipboardSync {
    /// Both sides listed `clipboard.media`: images and files may go both ways.
    media: bool,
    next_seq: u64,
    outgoing: Option<Outgoing>,
    next_part_us: u64,
    joining: Option<Joining>,
    /// The highest `seq` received (whole or begun).
    last_remote_seq: u64,
    /// Fingerprint of the item both sides have now (last sent or last received).
    shared: Option<(usize, u64)>,
    dropped: Dropped,
}

fn fingerprint_text(text: &str) -> (usize, u64) {
    let mut h = DefaultHasher::new();
    0u8.hash(&mut h);
    text.hash(&mut h);
    (text.len(), h.finish())
}

fn fingerprint(item: &ClipboardItem) -> (usize, u64) {
    match item {
        ClipboardItem::Text(text) => fingerprint_text(text),
        ClipboardItem::Png(bytes) => {
            let mut h = DefaultHasher::new();
            1u8.hash(&mut h);
            bytes.hash(&mut h);
            (bytes.len(), h.finish())
        }
        ClipboardItem::Files(files) => {
            let mut h = DefaultHasher::new();
            2u8.hash(&mut h);
            files.hash(&mut h);
            (item.size(), h.finish())
        }
    }
}

/// Bytes `c` takes inside a JSON string as serde_json writes it.
fn escaped_len(c: char) -> usize {
    match c {
        '"' | '\\' | '\u{8}' | '\u{c}' | '\n' | '\r' | '\t' => 2,
        c if (c as u32) < 0x20 => 6,
        c => c.len_utf8(),
    }
}

/// Index of the first byte in `bytes` that is not a 1-byte JSON-safe ASCII character
/// (`0x20..0x80` excluding `"` and `\`), or `bytes.len()` if all bytes are safe.
#[inline]
fn json_safe_ascii_prefix(bytes: &[u8]) -> usize {
    const HI: u64 = 0x8080_8080_8080_8080;
    const LO: u64 = 0x0101_0101_0101_0101;
    const CTRL_SUB: u64 = 0x2020_2020_2020_2020;
    const QUOTE: u64 = 0x2222_2222_2222_2222;
    const BACKSLASH: u64 = 0x5c5c_5c5c_5c5c_5c5c;

    let mut pos = 0usize;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk else { continue };
        let w = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
        let non_ascii = w & HI;
        let ctrl = (w & !HI).wrapping_sub(CTRL_SUB) & HI;
        let xq = w ^ QUOTE;
        let quote = xq.wrapping_sub(LO) & !xq & HI;
        let xb = w ^ BACKSLASH;
        let backslash = xb.wrapping_sub(LO) & !xb & HI;
        let bad = non_ascii | ctrl | quote | backslash;
        if bad != 0 {
            return pos.saturating_add(usize::try_from(bad.trailing_zeros() >> 3).unwrap_or(0));
        }
        pos = pos.saturating_add(8);
    }
    for &b in chunks.remainder() {
        if !(0x20..0x80).contains(&b) || b == b'"' || b == b'\\' {
            return pos;
        }
        pos = pos.saturating_add(1);
    }
    pos
}

/// The byte length of the longest prefix of `text` whose escaped length fits `budget`
/// (at least one character, so a part always makes progress).
fn part_len(text: &str, budget: usize) -> usize {
    let bytes = text.as_bytes();
    let mut pos = 0usize;
    let mut used = 0usize;
    while pos < bytes.len() {
        let rem_budget = budget.saturating_sub(used);
        if rem_budget == 0 && pos > 0 {
            return pos;
        }
        let max_scan = bytes.len().saturating_sub(pos).min(rem_budget);
        if max_scan > 0 {
            let slice = bytes.get(pos..pos.saturating_add(max_scan)).unwrap_or_default();
            let safe = json_safe_ascii_prefix(slice);
            pos = pos.saturating_add(safe);
            used = used.saturating_add(safe);
            if safe == max_scan {
                if pos == bytes.len() || used >= budget {
                    return pos;
                }
                continue;
            }
        }
        let Some(&b) = bytes.get(pos) else {
            return pos;
        };
        let (char_len, esc_len) = if b < 0x80 {
            let esc = match b {
                b'"' | b'\\' | 0x08 | 0x0c | b'\n' | b'\r' | b'\t' => 2,
                0..=0x1f => 6,
                _ => 1,
            };
            (1usize, esc)
        } else {
            let Some(c) = text.get(pos..).and_then(|t| t.chars().next()) else {
                return pos;
            };
            (c.len_utf8(), escaped_len(c))
        };
        if used.saturating_add(esc_len) > budget && pos > 0 {
            return pos;
        }
        pos = pos.saturating_add(char_len);
        used = used.saturating_add(esc_len);
    }
    text.len()
}

impl ClipboardSync {
    /// A text-only sync (`clipboard.text`).
    pub fn new() -> Self {
        Self::default()
    }

    /// A sync that also carries images and files: both sides listed `clipboard.media`.
    pub fn with_media(media: bool) -> Self {
        Self { media, ..Self::default() }
    }

    /// Whether images and files may go both ways.
    pub fn media(&self) -> bool {
        self.media
    }

    /// The local clipboard now holds `text`: [`Self::offer_item`] of a text.
    pub fn offer(&mut self, text: &str) -> Offer {
        if text.len() > MAX_CLIPBOARD_TEXT {
            self.dropped.local_too_large = self.dropped.local_too_large.saturating_add(1);
            return Offer::TooLarge;
        }
        let print = fingerprint_text(text);
        if self.shared == Some(print) {
            return Offer::Unchanged;
        }
        self.shared = Some(print);
        self.next_seq = self.next_seq.saturating_add(1);
        self.outgoing =
            Some(Outgoing { seq: self.next_seq, kind: None, payload: text.to_owned(), sent: 0 });
        Offer::Queued(self.next_seq)
    }

    /// The local clipboard now holds `item`: queue it for the peer, unless it is what both
    /// sides already have. A newer item replaces an older one still being sent.
    pub fn offer_item(&mut self, item: ClipboardItem) -> Offer {
        match item.check() {
            Ok(()) => {}
            Err(ItemError::TooLarge) => {
                self.dropped.local_too_large = self.dropped.local_too_large.saturating_add(1);
                return Offer::TooLarge;
            }
            Err(ItemError::Invalid) => return Offer::Unsupported,
        }
        if item.is_media() && !self.media {
            return Offer::Unsupported;
        }
        let print = fingerprint(&item);
        if self.shared == Some(print) {
            return Offer::Unchanged;
        }
        self.shared = Some(print);
        self.next_seq = self.next_seq.saturating_add(1);
        let kind = item.kind();
        let payload = match item {
            ClipboardItem::Text(text) => text,
            ClipboardItem::Png(png) => B64.encode(&png),
            media => B64.encode(media.encode().unwrap_or_default()),
        };
        self.outgoing = Some(Outgoing { seq: self.next_seq, kind, payload, sent: 0 });
        Offer::Queued(self.next_seq)
    }

    /// The next part to send at `now_us`, at most one per [`PART_INTERVAL_US`].
    pub fn next_part(&mut self, now_us: u64) -> Option<ClipboardPart> {
        if now_us < self.next_part_us {
            return None;
        }
        let out = self.outgoing.as_mut()?;
        let rest = out.payload.get(out.sent..).unwrap_or_default();
        // Base64 payloads are pure safe ASCII, so each byte takes 1 JSON byte.
        let len = if out.kind.is_some() {
            rest.len().min(MAX_PART_ENCODED)
        } else {
            part_len(rest, MAX_PART_ENCODED)
        };
        let whole = out.sent == 0 && len == out.payload.len();
        let part = ClipboardPart {
            seq: out.seq,
            text: rest.get(..len).unwrap_or_default().to_owned(),
            offset: (!whole).then_some(out.sent as u64),
            total: (!whole).then_some(out.payload.len() as u64),
            kind: out.kind.map(str::to_owned),
        };
        out.sent = out.sent.saturating_add(len);
        if out.sent >= out.payload.len() {
            self.outgoing = None;
        }
        self.next_part_us = now_us.saturating_add(PART_INTERVAL_US);
        Some(part)
    }

    /// When [`Self::next_part`] gives a part next; `None` when nothing waits.
    pub fn next_deadline_us(&self) -> Option<u64> {
        self.outgoing.as_ref().map(|_| self.next_part_us)
    }

    /// Drops the unsent parts of the item being sent (the session lost control). The peer
    /// drops the begun item when the next one starts.
    pub fn cancel_outgoing(&mut self) {
        self.outgoing = None;
    }

    /// Whether an item is still being sent.
    pub fn sending(&self) -> bool {
        self.outgoing.is_some()
    }

    /// Takes one received part. `Ok(Some((seq, item)))` when it completes an item: set the
    /// local clipboard to it. A completed item ends a local item still being sent (the
    /// peer's is newer), so both sides end with the same item.
    pub fn receive(
        &mut self,
        part: ClipboardPart,
    ) -> Result<Option<(u64, ClipboardItem)>, PartError> {
        let result = self.join(part).and_then(|done| match done {
            None => Ok(None),
            Some((seq, None, text)) => Ok(Some((seq, ClipboardItem::Text(text)))),
            Some((seq, Some(kind), payload)) => {
                let bytes = B64.decode(payload.as_bytes()).map_err(|_| PartError::Invalid)?;
                match ClipboardItem::decode(&kind, bytes) {
                    Ok(item) => Ok(Some((seq, item))),
                    Err(ItemError::TooLarge) => Err(PartError::TooLarge),
                    Err(ItemError::Invalid) => Err(PartError::Invalid),
                }
            }
        });
        match &result {
            Err(PartError::TooLarge) => {
                self.dropped.remote_too_large = self.dropped.remote_too_large.saturating_add(1);
            }
            Err(_) => {
                self.dropped.remote_invalid = self.dropped.remote_invalid.saturating_add(1);
            }
            Ok(Some((_, item))) => {
                self.shared = Some(fingerprint(item));
                self.outgoing = None;
            }
            Ok(None) => {}
        }
        result
    }

    /// The bound on a payload of `kind`, or `None` for a kind this side did not agree to.
    fn payload_bound(&self, kind: Option<&str>) -> Option<usize> {
        match kind {
            None => Some(MAX_CLIPBOARD_TEXT),
            Some(KIND_PNG | KIND_FILES) if self.media => Some(MAX_MEDIA_PAYLOAD),
            Some(_) => None,
        }
    }

    fn join(&mut self, part: ClipboardPart) -> Result<Option<JoinedPart>, PartError> {
        let ClipboardPart { seq, text, offset, total, kind } = part;
        match (offset, total) {
            (None, None) | (Some(0), Some(_)) => {
                if seq <= self.last_remote_seq {
                    return Err(PartError::OutOfOrder);
                }
                self.last_remote_seq = seq;
                self.joining = None;
            }
            (Some(_), Some(_)) => {}
            _ => return Err(PartError::Invalid),
        }
        let Some(bound) = self.payload_bound(kind.as_deref()) else {
            self.joining = None;
            return Err(PartError::Invalid);
        };
        match (offset, total) {
            (None, None) => {
                if text.len() > bound {
                    return Err(PartError::TooLarge);
                }
                Ok(Some((seq, kind, text)))
            }
            (Some(0), Some(total)) => {
                let total = usize::try_from(total).unwrap_or(usize::MAX);
                if total > bound {
                    return Err(PartError::TooLarge);
                }
                self.joining = Some(Joining {
                    seq,
                    kind: kind.clone(),
                    total,
                    payload: String::with_capacity(total.min(1 << 20)),
                });
                self.append(seq, 0, kind, text)
            }
            (Some(offset), Some(_)) => self.append(seq, offset, kind, text),
            _ => Err(PartError::Invalid),
        }
    }

    fn append(
        &mut self,
        seq: u64,
        offset: u64,
        kind: Option<String>,
        text: String,
    ) -> Result<Option<JoinedPart>, PartError> {
        let Some(joining) = self.joining.as_mut() else { return Err(PartError::OutOfOrder) };
        if joining.seq != seq || joining.payload.len() as u64 != offset || joining.kind != kind {
            self.joining = None;
            return Err(PartError::OutOfOrder);
        }
        if joining.payload.len().saturating_add(text.len()) > joining.total {
            self.joining = None;
            return Err(PartError::Invalid);
        }
        joining.payload.push_str(&text);
        if joining.payload.len() < joining.total {
            return Ok(None);
        }
        let done = self.joining.take().map(|j| (j.seq, j.kind, j.payload));
        Ok(done)
    }

    /// Counts a local item the caller refused for size before offering it.
    pub fn note_local_too_large(&mut self) {
        self.dropped.local_too_large = self.dropped.local_too_large.saturating_add(1);
    }

    /// Counts a received `clipboard` message the caller could not parse.
    pub fn note_remote_invalid(&mut self) {
        self.dropped.remote_invalid = self.dropped.remote_invalid.saturating_add(1);
    }

    /// Refused items and parts so far.
    pub fn dropped(&self) -> Dropped {
        self.dropped
    }
}

#[cfg(test)]
#[path = "clipboard_tests.rs"]
mod tests;
