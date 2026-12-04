//! The chat text's saved copy (`text.rs`): a doc read back from it holds a range of an immutable
//! owned buffer read from the file, sharing one allocation across all docs of a snapshot without
//! `mmap` (avoiding `SIGBUS` on external truncation and data-race UB on in-place modification).
//!
//! The file: `MAGIC` (8 bytes), the metadata's length (`u64` little-endian), the metadata as JSON
//! (every doc's key, stamp, messages and the range of its text), then every doc's text, one after
//! the other. A text is the doc's whole flattened text (valid UTF-8, checked when read back).
//!
//! The file is replaced whole (a synced temporary copy renamed over it,
//! `home_fs::write_index_file`), and each opened snapshot holds its own immutable copy until the
//! last doc referencing it is dropped.

use std::fs::File;
use std::io;
use std::sync::Arc;

use serde::{Deserialize, Serialize};

/// The first bytes of a saved copy: its kind and layout version.
pub(super) const MAGIC: &[u8; 8] = b"cmxtxt\x00\x02";
const HEADER: usize = 16;

/// A doc's text: its own, or (`mapped`) a range of a mapped saved copy, `own` then empty.
#[derive(Clone, Default)]
pub(super) struct Text {
    own: String,
    mapped: Option<Range>,
}

#[derive(Clone)]
struct Range {
    map: Arc<Map>,
    start: usize,
    len: usize,
}

impl Range {
    fn as_str(&self) -> &str {
        let Some(end) = self.start.checked_add(self.len) else {
            return "";
        };
        match &self.map.backing {
            Backing::Utf8(text) => text.get(self.start..end).unwrap_or_default(),
            Backing::Bytes(bytes) => bytes
                .get(self.start..end)
                .and_then(|slice| std::str::from_utf8(slice).ok())
                .unwrap_or_default(),
        }
    }
}

impl Text {
    pub(super) fn as_str(&self) -> &str {
        self.mapped.as_ref().map_or(&self.own, Range::as_str)
    }

    /// The text to edit: a mapped text is copied into one of its own first.
    pub(super) fn to_mut(&mut self) -> &mut String {
        if let Some(range) = self.mapped.take() {
            self.own = range.as_str().to_owned();
        }
        &mut self.own
    }

    pub(super) fn is_mapped(&self) -> bool {
        self.mapped.is_some()
    }
}

impl std::ops::Deref for Text {
    type Target = str;
    fn deref(&self) -> &str {
        self.as_str()
    }
}

impl From<String> for Text {
    fn from(own: String) -> Self {
        Text { own, mapped: None }
    }
}

impl PartialEq for Text {
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Eq for Text {}

impl std::fmt::Debug for Text {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self.as_str(), f)
    }
}

impl Serialize for Text {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for Text {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(Text::from)
    }
}

enum Backing {
    Utf8(Box<str>),
    Bytes(Box<[u8]>),
}

/// A saved copy (or its texts region), read into an immutable owned buffer.
pub(super) struct Map {
    offset: usize,
    backing: Backing,
}

fn read_bounded(file: &File, len: u64) -> io::Result<Vec<u8>> {
    use std::io::Read as _;
    let cap = usize::try_from(len).map_err(|_| io::Error::other("chat text: too large"))?;
    let mut bytes = Vec::new();
    bytes
        .try_reserve(cap.min(1024 * 1024))
        .map_err(|_| io::Error::other("chat text: out of memory"))?;
    (&*file).take(len).read_to_end(&mut bytes)?;
    Ok(bytes)
}

impl Map {
    /// Reads at most `len` bytes from `file` into an immutable owned snapshot.
    pub(super) fn of(file: &File, len: u64) -> io::Result<Map> {
        let bytes = read_bounded(file, len)?;
        let backing = match String::from_utf8(bytes) {
            Ok(text) => Backing::Utf8(text.into_boxed_str()),
            Err(err) => Backing::Bytes(err.into_bytes().into_boxed_slice()),
        };
        Ok(Map { offset: 0, backing })
    }

    #[allow(dead_code)]
    pub(super) fn bytes(&self) -> &[u8] {
        match &self.backing {
            Backing::Utf8(text) => text.as_bytes(),
            Backing::Bytes(bytes) => bytes,
        }
    }

    /// The text at `at..at+len` of the texts (which start after the metadata), when it is inside
    /// the map and valid UTF-8.
    pub(super) fn text(self: &Arc<Self>, texts: usize, at: u64, len: u32) -> Option<Text> {
        let start = texts.checked_add(usize::try_from(at).ok()?)?.checked_sub(self.offset)?;
        let len = usize::try_from(len).ok()?;
        let end = start.checked_add(len)?;
        match &self.backing {
            Backing::Utf8(text) => {
                text.get(start..end)?;
            }
            Backing::Bytes(bytes) => {
                std::str::from_utf8(bytes.get(start..end)?).ok()?;
            }
        }
        Some(Text { own: String::new(), mapped: Some(Range { map: self.clone(), start, len }) })
    }
}

/// The bytes of a saved copy: `MAGIC`, the length of `meta`'s JSON, it, then `texts` in order.
pub(super) fn encode<'a>(
    meta: &impl Serialize,
    texts: impl Iterator<Item = &'a str>,
    text_bytes: usize,
) -> serde_json::Result<Vec<u8>> {
    let meta = serde_json::to_vec(meta)?;
    let mut bytes = Vec::with_capacity(HEADER + meta.len() + text_bytes);
    bytes.extend_from_slice(MAGIC);
    bytes.extend_from_slice(&(meta.len() as u64).to_le_bytes());
    bytes.extend_from_slice(&meta);
    for text in texts {
        bytes.extend_from_slice(text.as_bytes());
    }
    Ok(bytes)
}

/// Reads the saved copy `file` (at most `most` bytes) and its metadata: the map (holding only the
/// texts tail), the metadata, and where its texts start. None: too large, or not a copy of this
/// layout.
pub(super) fn open<M: for<'de> Deserialize<'de>>(
    file: &File,
    most: u64,
) -> Option<(Arc<Map>, M, usize)> {
    use std::io::{Read as _, Seek as _};
    let len = file.metadata().ok()?.len();
    if len > most || len < HEADER as u64 {
        return None;
    }
    (&*file).seek(io::SeekFrom::Start(0)).ok()?;
    let mut header = [0_u8; HEADER];
    (&*file).read_exact(&mut header).ok()?;
    if header.get(..MAGIC.len())? != MAGIC {
        return None;
    }
    let meta_len = u64::from_le_bytes(header.get(MAGIC.len()..HEADER)?.try_into().ok()?);
    let meta_len_usize = usize::try_from(meta_len).ok()?;
    let texts = HEADER.checked_add(meta_len_usize)?;
    let remaining = len.checked_sub(u64::try_from(texts).ok()?)?;
    let meta_bytes = read_bounded(file, meta_len).ok()?;
    if meta_bytes.len() != meta_len_usize {
        return None;
    }
    let meta = serde_json::from_slice(&meta_bytes).ok()?;
    drop(meta_bytes);
    let mut map = Map::of(file, remaining).ok()?;
    map.offset = texts;
    Some((Arc::new(map), meta, texts))
}
