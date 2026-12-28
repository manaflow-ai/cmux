//! Text compiled into the binary zstd-compressed, inflated on first use.
//!
//! `include_str!` puts a file's bytes into the binary as they are. The JSON
//! catalogs the cmux binary reads (the settings schema, the resource
//! operation catalog, the action catalog, the Cloud operation catalog) were
//! 13 MB of the macOS `bin/cmux`, some of them twice; zstd packs them 25 to 35
//! times smaller. [`packed_str!`] takes the same `include_str!` call,
//! compresses the file when the crate compiles, and gives a [`PackedStr`]:
//!
//! ```ignore
//! static CATALOG: cmux_embed::PackedStr =
//!     cmux_embed::packed_str!(include_str!("../spec/catalog.json"));
//!
//! let value: serde_json::Value = serde_json::from_str(&CATALOG.inflate())?;
//! let text: &'static str = CATALOG.get();
//! ```
//!
//! Inflating costs about 1 ms per MB. Use [`PackedStr::inflate`] when the text
//! is parsed once and the parse is what is kept, so the text is not held for
//! the life of the process; use [`PackedStr::get`] when a `&'static str` is
//! borrowed (inflated once, then kept, as the `include_str!` text was).

use std::sync::OnceLock;

/// `packed_str!(include_str!("path"))`: the file, zstd-compressed at compile
/// time, as a [`PackedStr`]. The path is resolved as `include_str!` resolves
/// it (relative to the calling file, `concat!("a", "b")`, or
/// `concat!(env!("CARGO_MANIFEST_DIR"), "/path")`), the file is a rebuild
/// dependency, and the build proves the bytes inflate back to the file.
pub use cmux_embed_macros::packed_str;

/// `minified_json_str!(include_str!("path"))`: validates the file as RFC 8259
/// JSON at compile time, strips insignificant whitespace, and expands to a
/// plain `&'static str`. Keeps clean-page sharing across processes with zero
/// runtime inflation.
pub use cmux_embed_macros::minified_json_str;

/// `packed_struct!(Expr)`: compresses all string literals and `include_str!` calls
/// inside a struct initializer into one zstd-19 pool, decoded lazily on first call.
pub use cmux_embed_macros::packed_files;
pub use cmux_embed_macros::packed_struct;

/// A text compiled in zstd-compressed by [`packed_str!`].
pub struct PackedStr {
    packed: &'static [u8],
    len: usize,
    text: OnceLock<&'static str>,
}

impl PackedStr {
    /// What [`packed_str!`] expands to; not for direct use.
    #[doc(hidden)]
    pub const fn __new(packed: &'static [u8], len: usize) -> Self {
        Self { packed, len, text: OnceLock::new() }
    }

    /// The text, inflated on the first call and kept for the life of the
    /// process.
    pub fn get(&'static self) -> &'static str {
        self.text.get_or_init(|| self.inflate().leak())
    }

    /// A new copy of the text. [`packed_str!`] proved at compile time that the
    /// bytes inflate to the file, so this is the file's text; it is empty only
    /// if the binary itself is damaged.
    pub fn inflate(&self) -> String {
        if let Some(text) = self.text.get() {
            return (*text).to_owned();
        }
        zstd::bulk::decompress(self.packed, self.len)
            .ok()
            .and_then(|bytes| String::from_utf8(bytes).ok())
            .unwrap_or_default()
    }

    /// The text's length in bytes.
    pub const fn len(&self) -> usize {
        self.len
    }

    /// True for an empty text.
    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// The compressed length: what the text costs in the binary.
    pub const fn packed_len(&self) -> usize {
        self.packed.len()
    }
}

/// Sequential reader over a zstd-packed UTF-8 string pool emitted by [`packed_struct!`].
pub struct StrCursor {
    text: &'static str,
    lens: &'static [u8],
    pos: usize,
    len_idx: usize,
}

impl StrCursor {
    /// What [`packed_struct!`] expands to; not for direct use.
    #[doc(hidden)]
    pub const fn __new(text: &'static str, lens: &'static [u8]) -> Self {
        Self { text, lens, pos: 0, len_idx: 0 }
    }

    /// Reads the next packed string slice in field order.
    #[doc(hidden)]
    #[inline(never)]
    pub fn __next(&mut self) -> &'static str {
        let mut len: usize = 0;
        let mut shift: u32 = 0;
        while let Some(&byte) = self.lens.get(self.len_idx) {
            self.len_idx = self.len_idx.saturating_add(1);
            if shift < usize::BITS {
                len |= usize::from(byte & 0x7f) << shift;
            }
            if byte & 0x80 == 0 {
                break;
            }
            shift = shift.saturating_add(7);
        }
        let start = self.pos;
        let end = start.saturating_add(len);
        self.pos = end;
        self.text.get(start..end).unwrap_or("")
    }
}

/// A solid-packed table of named UTF-8 files compressed into one zstd-19 blob by
/// [`packed_files!`].
pub struct PackedFiles {
    blob: PackedStr,
    entries: &'static [(&'static str, u32, u32)],
}

impl PackedFiles {
    /// What [`packed_files!`] expands to; not for direct use.
    #[doc(hidden)]
    pub const fn __new(blob: PackedStr, entries: &'static [(&'static str, u32, u32)]) -> Self {
        Self { blob, entries }
    }

    /// Looks up `key`, inflating and caching the solid blob on first call.
    #[inline(never)]
    pub fn get(&'static self, key: &str) -> Option<&'static str> {
        let &(_, off, len) = self.entries.iter().find(|(k, _, _)| *k == key)?;
        let text = self.blob.get();
        let start = off as usize;
        let end = start.saturating_add(len as usize);
        text.get(start..end)
    }

    /// Returns the entry keys in declaration order without inflating the payload.
    pub fn keys(&self) -> impl ExactSizeIterator<Item = &'static str> + '_ {
        self.entries.iter().map(|(k, _, _)| *k)
    }

    /// Iterates `(key, text)` in declaration order, inflating and caching the blob once.
    pub fn iter(&'static self) -> impl ExactSizeIterator<Item = (&'static str, &'static str)> {
        let text = self.blob.get();
        self.entries.iter().map(move |&(k, off, len)| {
            let start = off as usize;
            let end = start.saturating_add(len as usize);
            (k, text.get(start..end).unwrap_or_default())
        })
    }

    /// Inflates the solid blob transiently without caching it for the process.
    pub fn inflate_blob(&self) -> String {
        self.blob.inflate()
    }

    /// Slices `key` out of an already-inflated blob returned by [`Self::inflate_blob`].
    #[inline(never)]
    pub fn slice<'a>(&self, inflated: &'a str, key: &str) -> Option<&'a str> {
        let &(_, off, len) = self.entries.iter().find(|(k, _, _)| *k == key)?;
        let start = off as usize;
        let end = start.saturating_add(len as usize);
        inflated.get(start..end)
    }

    /// Inflates all `(key, text)` pairs transiently without caching the blob.
    pub fn inflate_all(&self) -> Vec<(&'static str, String)> {
        let text = self.blob.inflate();
        self.entries
            .iter()
            .map(|&(k, off, len)| {
                let start = off as usize;
                let end = start.saturating_add(len as usize);
                (k, text.get(start..end).unwrap_or_default().to_owned())
            })
            .collect()
    }

    /// Number of entries in the table.
    pub const fn len(&self) -> usize {
        self.entries.len()
    }

    /// True when the table has no entries.
    pub const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Total uncompressed bytes of unique files in the solid blob.
    pub const fn raw_len(&self) -> usize {
        self.blob.len()
    }

    /// Compressed bytes of the solid blob in the binary.
    pub const fn packed_len(&self) -> usize {
        self.blob.packed_len()
    }
}
