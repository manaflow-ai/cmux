//! One chunk on the wire: a small header, then the payload.
//!
//! ```text
//! tag:u8  raw_len:varint  [dict:u32le]  [hash:32]  payload
//! ```
//!
//! The encoder only keeps a compressed payload smaller than the raw bytes;
//! otherwise it stores. So a frame is never more than `raw + MAX_OVERHEAD`,
//! and a reference frame (a chunk the receiver already has) is 34 bytes
//! whatever the chunk's size.

use std::cell::RefCell;
use std::io;

/// Most header bytes a frame adds to its raw payload (tag, a 10-byte varint, a dictionary id).
pub const MAX_OVERHEAD: usize = 1 + 10 + 4;

/// Upper bound on retained thread-local zstd scratch buffer so a rare giant chunk does not stay pinned.
const MAX_RETAINED_SCRATCH: usize = 2 << 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Encoding {
    /// The raw bytes.
    Store,
    /// zstd at a level.
    Zstd(i32),
    /// zstd with a trained dictionary.
    ZstdDict(i32, u32),
    /// A chunk the receiver already holds, named by its BLAKE3 hash.
    Ref,
}

const TAG_STORE: u8 = 0;
const TAG_ZSTD: u8 = 1;
const TAG_ZSTD_DICT: u8 = 2;
const TAG_REF: u8 = 3;

struct ZstdCompressSlot {
    level: i32,
    compressor: zstd::bulk::Compressor<'static>,
    scratch: Vec<u8>,
}

thread_local! {
    static ZSTD_COMPRESSOR: RefCell<Option<ZstdCompressSlot>> = const { RefCell::new(None) };
    static ZSTD_DICT_SCRATCH: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
    static ZSTD_DECOMPRESSOR: RefCell<Option<zstd::bulk::Decompressor<'static>>> =
        const { RefCell::new(None) };
}

/// Converts a non-negative finite `f64` to `usize` by truncation, saturating at `0` / `usize::MAX`.
#[inline]
fn f64_to_usize_trunc(v: f64) -> usize {
    const MANT_MASK: u64 = 0x000f_ffff_ffff_ffff;
    const MANT_LEAD: u64 = 1u64 << 52;
    if v.is_nan() || v < 1.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp = ((bits >> 52) & 0x7ff).wrapping_sub(1023);
    if exp >= 63 {
        return usize::MAX;
    }
    let mant = (bits & MANT_MASK) | MANT_LEAD;
    let val =
        if exp >= 52 { mant << exp.wrapping_sub(52) } else { mant >> 52u64.wrapping_sub(exp) };
    usize::try_from(val).unwrap_or(usize::MAX)
}

#[inline]
fn varint_len(mut v: u64) -> usize {
    let mut n = 1usize;
    while v >= 0x80 {
        v >>= 7;
        n = n.wrapping_add(1);
    }
    n
}

#[inline]
fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        let [lo, ..] = v.to_le_bytes();
        out.push(lo | 0x80);
        v >>= 7;
    }
    let [lo, ..] = v.to_le_bytes();
    out.push(lo);
}

#[inline]
fn get_varint(buf: &[u8], at: &mut usize) -> io::Result<u64> {
    let first = *buf.get(*at).ok_or_else(short)?;
    *at = at.wrapping_add(1);
    if first < 0x80 {
        return Ok(u64::from(first));
    }
    let mut v = u64::from(first & 0x7f);
    for shift in (7..70).step_by(7) {
        let b = *buf.get(*at).ok_or_else(short)?;
        *at = at.wrapping_add(1);
        v |= u64::from(b & 0x7f) << shift;
        if b < 0x80 {
            return Ok(v);
        }
    }
    Err(io::Error::new(io::ErrorKind::InvalidData, "varint too long"))
}

fn array<const N: usize>(b: &[u8]) -> io::Result<[u8; N]> {
    b.try_into().map_err(|_| short())
}

fn short() -> io::Error {
    io::Error::new(io::ErrorKind::UnexpectedEof, "short frame")
}

/// Compresses `raw` using a thread-local `zstd::bulk::Compressor` + scratch buffer, returning a
/// fully-framed `TAG_ZSTD` packet iff the compressed size is strictly below `limit`.
fn encode_zstd_if_smaller(raw: &[u8], level: i32, limit: usize) -> Option<Vec<u8>> {
    ZSTD_COMPRESSOR.with(|cell| {
        let Ok(mut guard) = cell.try_borrow_mut() else {
            let payload = zstd::bulk::compress(raw, level).ok()?;
            if payload.len() >= limit {
                return None;
            }
            let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
            let cap = 1usize.saturating_add(varint_len(len)).saturating_add(payload.len());
            let mut out = Vec::with_capacity(cap);
            out.push(TAG_ZSTD);
            put_varint(&mut out, len);
            out.extend_from_slice(&payload);
            return Some(out);
        };
        let need_new = !matches!(guard.as_ref(), Some(s) if s.level == level);
        if need_new {
            let scratch = guard.take().map_or_else(Vec::new, |s| s.scratch);
            let compressor = zstd::bulk::Compressor::new(level).ok()?;
            *guard = Some(ZstdCompressSlot { level, compressor, scratch });
        }
        let slot = guard.as_mut()?;
        let bound = zstd::zstd_safe::compress_bound(raw.len());
        if slot.scratch.len() < bound {
            slot.scratch.resize(bound, 0);
        }
        let written = slot.compressor.compress_to_buffer(raw, slot.scratch.as_mut_slice()).ok();
        let result = written.and_then(|n| {
            if n >= limit {
                return None;
            }
            let payload = slot.scratch.get(..n)?;
            let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
            let cap = 1usize.saturating_add(varint_len(len)).saturating_add(n);
            let mut out = Vec::with_capacity(cap);
            out.push(TAG_ZSTD);
            put_varint(&mut out, len);
            out.extend_from_slice(payload);
            Some(out)
        });
        if slot.scratch.capacity() > MAX_RETAINED_SCRATCH {
            slot.scratch = Vec::new();
        }
        result
    })
}

/// Compresses `raw` with dictionary `id` into a thread-local scratch buffer, returning a
/// fully-framed `TAG_ZSTD_DICT` packet iff the compressed size is strictly below `limit`.
fn encode_zstd_dict_if_smaller(
    raw: &[u8],
    level: i32,
    id: u32,
    limit: usize,
    dicts: &dyn Dicts,
) -> Option<Vec<u8>> {
    ZSTD_DICT_SCRATCH.with(|cell| {
        let Ok(mut scratch) = cell.try_borrow_mut() else {
            let payload = dicts.compress(id, level, raw)?;
            if payload.len() >= limit {
                return None;
            }
            let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
            let cap = 5usize.saturating_add(varint_len(len)).saturating_add(payload.len());
            let mut out = Vec::with_capacity(cap);
            out.push(TAG_ZSTD_DICT);
            put_varint(&mut out, len);
            out.extend_from_slice(&id.to_le_bytes());
            out.extend_from_slice(&payload);
            return Some(out);
        };
        let bound = zstd::zstd_safe::compress_bound(raw.len());
        if scratch.len() < bound {
            scratch.resize(bound, 0);
        }
        let written = dicts.compress_into(id, level, raw, scratch.as_mut_slice());
        let result = written.and_then(|n| {
            if n >= limit {
                return None;
            }
            let payload = scratch.get(..n)?;
            let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
            let cap = 5usize.saturating_add(varint_len(len)).saturating_add(n);
            let mut out = Vec::with_capacity(cap);
            out.push(TAG_ZSTD_DICT);
            put_varint(&mut out, len);
            out.extend_from_slice(&id.to_le_bytes());
            out.extend_from_slice(payload);
            Some(out)
        });
        if scratch.capacity() > MAX_RETAINED_SCRATCH {
            *scratch = Vec::new();
        }
        result
    })
}

fn zstd_decompress(payload: &[u8], raw_len: usize) -> io::Result<Vec<u8>> {
    ZSTD_DECOMPRESSOR.with(|cell| {
        let Ok(mut guard) = cell.try_borrow_mut() else {
            return zstd::bulk::decompress(payload, raw_len);
        };
        let decompressor = match guard.as_mut() {
            Some(d) => d,
            None => guard.insert(zstd::bulk::Decompressor::new()?),
        };
        decompressor.decompress(payload, raw_len)
    })
}

/// Dictionaries by id, for the encoder and decoder.
pub trait Dicts {
    fn get(&self, id: u32) -> Option<&[u8]>;

    /// zstd with dictionary `id`. The default prepares the dictionary on every call; a store that
    /// sends many chunks overrides it to prepare each dictionary once.
    fn compress(&self, id: u32, level: i32, raw: &[u8]) -> Option<Vec<u8>> {
        zstd::bulk::Compressor::with_dictionary(level, self.get(id)?)
            .and_then(|mut c| c.compress(raw))
            .ok()
    }

    /// Compresses `raw` with dictionary `id` directly into caller-provided `dst`, avoiding a
    /// temporary `Vec<u8>` allocation when implemented by a dictionary cache.
    fn compress_into(&self, id: u32, level: i32, raw: &[u8], dst: &mut [u8]) -> Option<usize> {
        let payload = self.compress(id, level, raw)?;
        let slot = dst.get_mut(..payload.len())?;
        slot.copy_from_slice(&payload);
        Some(payload.len())
    }

    fn decompress(&self, id: u32, payload: &[u8], raw_len: usize) -> io::Result<Vec<u8>> {
        let dict = self
            .get(id)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "unknown dictionary"))?;
        zstd::bulk::Decompressor::with_dictionary(dict)?.decompress(payload, raw_len)
    }
}

impl Dicts for () {
    fn get(&self, _: u32) -> Option<&[u8]> {
        None
    }
}

/// Encodes `raw` as `want` asks, falling back to store when the compressed
/// payload would not be smaller than `raw` times `keep_ratio`. Returns the
/// frame and the encoding it used. `Ref` writes the hash, not the bytes.
pub fn encode(
    raw: &[u8],
    want: Encoding,
    keep_ratio: f64,
    dicts: &dyn Dicts,
) -> (Vec<u8>, Encoding) {
    let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
    if want == Encoding::Ref {
        let cap = 33usize.saturating_add(varint_len(len));
        let mut out = Vec::with_capacity(cap);
        out.push(TAG_REF);
        put_varint(&mut out, len);
        out.extend_from_slice(blake3::hash(raw).as_bytes());
        return (out, Encoding::Ref);
    }
    let limit = f64_to_usize_trunc((raw.len() as f64) * keep_ratio.min(1.0));
    match want {
        Encoding::Zstd(level) => {
            if let Some(out) = encode_zstd_if_smaller(raw, level, limit) {
                return (out, want);
            }
        }
        Encoding::ZstdDict(level, id) => {
            if let Some(out) = encode_zstd_dict_if_smaller(raw, level, id, limit, dicts) {
                return (out, want);
            }
        }
        Encoding::Store | Encoding::Ref => {}
    }
    let cap = 1usize.saturating_add(varint_len(len)).saturating_add(raw.len());
    let mut out = Vec::with_capacity(cap);
    out.push(TAG_STORE);
    put_varint(&mut out, len);
    out.extend_from_slice(raw);
    (out, Encoding::Store)
}

/// What a frame decodes to.
pub enum Decoded {
    Bytes(Vec<u8>),
    /// The receiver looks the chunk up in its store; `len` checks it.
    Ref {
        hash: [u8; 32],
        len: u64,
    },
}

/// Decodes one frame; `raw_len` bounds the output so a hostile frame cannot balloon memory.
pub fn decode(frame: &[u8], dicts: &dyn Dicts) -> io::Result<Decoded> {
    let tag = *frame.first().ok_or_else(short)?;
    let mut at = 1usize;
    let raw_len = get_varint(frame, &mut at)?;
    let bad = |m: &str| io::Error::new(io::ErrorKind::InvalidData, m.to_string());
    if raw_len > 1 << 31 {
        return Err(bad("chunk too large"));
    }
    let raw_len_usize = usize::try_from(raw_len).map_err(|_| bad("chunk too large"))?;
    match tag {
        TAG_STORE => {
            let body = frame.get(at..).ok_or_else(short)?;
            if u64::try_from(body.len()).unwrap_or(u64::MAX) != raw_len {
                return Err(bad("stored length mismatch"));
            }
            Ok(Decoded::Bytes(body.to_vec()))
        }
        TAG_ZSTD => {
            let out = zstd_decompress(frame.get(at..).ok_or_else(short)?, raw_len_usize)?;
            if u64::try_from(out.len()).unwrap_or(u64::MAX) != raw_len {
                return Err(bad("zstd length mismatch"));
            }
            Ok(Decoded::Bytes(out))
        }
        TAG_ZSTD_DICT => {
            let id_end = at.saturating_add(4);
            let id = u32::from_le_bytes(array(frame.get(at..id_end).ok_or_else(short)?)?);
            at = id_end;
            let out = dicts.decompress(id, frame.get(at..).ok_or_else(short)?, raw_len_usize)?;
            if u64::try_from(out.len()).unwrap_or(u64::MAX) != raw_len {
                return Err(bad("zstd length mismatch"));
            }
            Ok(Decoded::Bytes(out))
        }
        TAG_REF => {
            let hash_end = at.saturating_add(32);
            let hash: [u8; 32] = array(frame.get(at..hash_end).ok_or_else(short)?)?;
            Ok(Decoded::Ref { hash, len: raw_len })
        }
        _ => Err(bad("unknown frame tag")),
    }
}

#[cfg(test)]
#[path = "frame_tests.rs"]
mod tests;
