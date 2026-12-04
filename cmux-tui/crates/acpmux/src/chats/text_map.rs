//! The chat text's saved copy, served in place (`text.rs`): a doc read back from it holds a range
//! of a read-only `MAP_PRIVATE` mapping of the file, not a heap copy of its text. Because the
//! mapping is read-only (`PROT_READ`), no copy-on-write dirty pages are ever faulted: the mapped
//! pages stay in clean file-backed page cache (`RssFile`, not `RssAnon` / dirty `phys_footprint`),
//! so the kernel drops and reads them back as needed (goal ram-baseline).
//!
//! The file: `MAGIC` (8 bytes), the metadata's length (`u64` little-endian), the metadata as JSON
//! (every doc's key, stamp, messages and the range of its text), then every doc's text, one after
//! the other. The texts tail is validated as UTF-8 once when opened (`std::str::from_utf8`), with
//! zero `from_utf8_unchecked` and no per-access re-validation.
//!
//! The file is written with mode 0600 inside the user's private state directory and only ever
//! replaced whole via an fsynced temporary copy renamed over it (`home_fs::write_index_file`),
//! never written in place or truncated by `acpmux`. An open mapping therefore continues reading
//! its immutable snapshot inode until the last doc referencing it is dropped.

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
        self.map.texts_str().get(self.start..end).unwrap_or_default()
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

/// A saved copy, mapped read-only on Unix (off Unix: validated `Box<str>` read via fallible
/// `try_reserve_exact` allocations).
pub(super) struct Map {
    offset: usize,
    #[cfg(unix)]
    start: *mut libc::c_void,
    #[cfg(unix)]
    len: usize,
    #[cfg(unix)]
    texts: *const str,
    #[cfg(not(unix))]
    texts: Box<str>,
}

// SAFETY: on Unix, `start..start+len` is a read-only `MAP_PRIVATE` mapping owned by `Map` until
// `Drop` calls `munmap`, and `texts` points into that immutable mapping (or the static empty
// `&str`). No thread mutates through either pointer, so `Send` and `Sync` are sound.
#[cfg(unix)]
unsafe impl Send for Map {}
#[cfg(unix)]
unsafe impl Sync for Map {}

impl Map {
    #[cfg(unix)]
    fn map_file(file: &File, len: usize) -> io::Result<Map> {
        use std::os::fd::AsRawFd as _;
        if len == 0 {
            return Ok(Map {
                offset: 0,
                start: std::ptr::null_mut(),
                len: 0,
                texts: std::ptr::from_ref(""),
            });
        }
        // SAFETY: asks the kernel for a fresh read-only `MAP_PRIVATE` mapping of `file` (owned for
        // the duration of the call). No existing address range is replaced, and `len` fits in
        // `isize` (checked by `open`).
        let start = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                len,
                libc::PROT_READ,
                libc::MAP_PRIVATE,
                file.as_raw_fd(),
                0,
            )
        };
        if start == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        Ok(Map { offset: 0, start, len, texts: std::ptr::from_ref("") })
    }

    #[cfg(unix)]
    fn bytes(&self) -> &[u8] {
        if self.len == 0 {
            return &[];
        }
        // SAFETY: `start..start+len` is the `PROT_READ | MAP_PRIVATE` mapping created by
        // `map_file`, unmapped only in `Drop`, with `len <= isize::MAX`. `acpmux` only publishes
        // the snapshot file (mode 0600) by atomic rename (`home_fs::write_index_file`), never
        // modifying or truncating it in place, so the mapped inode remains immutable for the
        // lifetime of `Map`.
        unsafe { std::slice::from_raw_parts(self.start.cast::<u8>(), self.len) }
    }

    fn texts_str(&self) -> &str {
        #[cfg(unix)]
        {
            // SAFETY: `self.texts` was constructed in `open` from a slice validated by
            // `std::str::from_utf8` inside `self.start..self.start+self.len` (or `""`), and the
            // read-only mapping stays pinned and immutable until `Drop` calls `munmap`.
            unsafe { &*self.texts }
        }
        #[cfg(not(unix))]
        {
            &self.texts
        }
    }

    /// The text at `at..at+len` of the texts (which start after the metadata), when it is inside
    /// the map and lies on UTF-8 character boundaries.
    pub(super) fn text(self: &Arc<Self>, texts: usize, at: u64, len: u32) -> Option<Text> {
        let start = texts.checked_add(usize::try_from(at).ok()?)?.checked_sub(self.offset)?;
        let len = usize::try_from(len).ok()?;
        let end = start.checked_add(len)?;
        self.texts_str().get(start..end)?;
        Some(Text { own: String::new(), mapped: Some(Range { map: self.clone(), start, len }) })
    }
}

#[cfg(unix)]
impl Drop for Map {
    fn drop(&mut self) {
        if self.len != 0 {
            // SAFETY: `start..start+len` is the mapping created by `map_file`, unmapped once here.
            unsafe {
                libc::munmap(self.start, self.len);
            }
        }
    }
}

#[cfg(not(unix))]
fn read_exact_bounded(file: &File, len: u64) -> io::Result<Vec<u8>> {
    use std::io::Read as _;
    const CHUNK: usize = 1024 * 1024;
    let total = usize::try_from(len)
        .ok()
        .filter(|&n| n <= isize::MAX as usize)
        .ok_or_else(|| io::Error::other("chat text: too large"))?;
    let mut bytes = Vec::new();
    let mut remaining = total;
    let mut reader = (&*file).take(len);
    while remaining > 0 {
        let step = remaining.min(CHUNK);
        if bytes.capacity() - bytes.len() < step {
            let grow = bytes.len().max(step).min(remaining);
            bytes
                .try_reserve_exact(grow)
                .map_err(|_| io::Error::other("chat text: out of memory"))?;
        }
        let start = bytes.len();
        bytes.resize(start + step, 0);
        let read = reader.read(&mut bytes[start..])?;
        bytes.truncate(start + read);
        if read == 0 {
            return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
        }
        remaining -= read;
    }
    Ok(bytes)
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

/// Maps the saved copy `file` (at most `most` bytes), parses its metadata, and validates its
/// texts tail as UTF-8 once: returns the map, the metadata, and where its texts start. `None` when
/// `file` is too large, is not a copy of this layout, or contains invalid UTF-8 text.
#[cfg(unix)]
pub(super) fn open<M: for<'de> Deserialize<'de>>(
    file: &File,
    most: u64,
) -> Option<(Arc<Map>, M, usize)> {
    let len = file.metadata().ok()?.len();
    if len > most || len < HEADER as u64 {
        return None;
    }
    let len = usize::try_from(len).ok().filter(|&n| n <= isize::MAX as usize)?;
    let mut map = Map::map_file(file, len).ok()?;
    let (meta, texts, texts_ptr) = {
        let bytes = map.bytes();
        if bytes.get(..MAGIC.len())? != MAGIC {
            return None;
        }
        let meta_len = u64::from_le_bytes(bytes.get(MAGIC.len()..HEADER)?.try_into().ok()?);
        let texts = HEADER.checked_add(usize::try_from(meta_len).ok()?)?;
        let meta = serde_json::from_slice(bytes.get(HEADER..texts)?).ok()?;
        let validated = std::str::from_utf8(bytes.get(texts..)?).ok()?;
        let texts_ptr = if validated.is_empty() {
            std::ptr::from_ref("")
        } else {
            std::ptr::from_ref(validated)
        };
        (meta, texts, texts_ptr)
    };
    map.offset = texts;
    map.texts = texts_ptr;
    Some((Arc::new(map), meta, texts))
}

#[cfg(not(unix))]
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
    let meta_bytes = read_exact_bounded(file, meta_len).ok()?;
    let meta = serde_json::from_slice(&meta_bytes).ok()?;
    drop(meta_bytes);
    let text_bytes = read_exact_bounded(file, remaining).ok()?;
    let text = String::from_utf8(text_bytes).ok()?.into_boxed_str();
    Some((Arc::new(Map { offset: texts, texts: text }), meta, texts))
}
