//! A sealed chunk: `[u8 version = 1][ciphertext][16-byte tag]`, XChaCha20-Poly1305 under the pair's seal
//! key. The nonce is the chunk id's first 24 bytes: the id is a keyed hash of the plaintext, so a nonce
//! repeats only for the same plaintext under the same key, which seals to the same bytes (deterministic,
//! SIV-style; this is what lets two copies of a chunk dedupe as ciphertext). The associated data is the
//! version and the whole id, and opening recomputes the id from the plaintext: a store, cache or relay
//! that returns other bytes, or a chunk filed under another id, fails with [`Error::Seal`].
//!
//! The plaintext inside is `[u8 codec][body]`: codec 0 is the bytes as they are, codec 1 is zstd. The id
//! is over the chunk's content, never its encoding, so a sender that compresses and one that does not
//! still dedupe against each other.

use crate::store::Store;
use crate::{ChunkId, Error, PairKey, Result};
use chacha20poly1305::aead::{AeadInPlace, KeyInit};
use chacha20poly1305::{Tag, XChaCha20Poly1305, XNonce};
use std::cell::RefCell;

/// The sealed form's version byte.
pub const VERSION: u8 = 1;
const TAG_LEN: usize = 16;
/// Bytes a seal adds to a chunk's encoded body: version, codec and tag.
pub const OVERHEAD: usize = 1 + 1 + TAG_LEN;
/// The largest sealed chunk (a [`crate::cdc::MAX`] chunk stored raw, plus the overhead).
pub const MAX_SEALED: usize = crate::cdc::MAX + OVERHEAD;

const CODEC_RAW: u8 = 0;
const CODEC_ZSTD: u8 = 1;
/// zstd level for chunks: fast enough for a phone, and most of the gain on text.
const ZSTD_LEVEL: i32 = 3;
/// Bytes zstd must save before a chunk is stored compressed (a PNG or a video gains nothing).
const ZSTD_MIN_GAIN: usize = 64;
/// Upper bound on retained thread-local scratch capacity so a rare oversized call cannot pin RAM.
const TLS_BUF_CAP_LIMIT: usize = 512 * 1024;

struct SealTls {
    cipher_key: [u8; 32],
    cipher: Option<XChaCha20Poly1305>,
    compressor: Option<zstd::bulk::Compressor<'static>>,
    decompressor: Option<zstd::bulk::Decompressor<'static>>,
    comp_buf: Vec<u8>,
    plain_buf: Vec<u8>,
    decomp_buf: Vec<u8>,
}

impl SealTls {
    const fn new() -> Self {
        Self {
            cipher_key: [0u8; 32],
            cipher: None,
            compressor: None,
            decompressor: None,
            comp_buf: Vec::new(),
            plain_buf: Vec::new(),
            decomp_buf: Vec::new(),
        }
    }

    fn trim_oversized(&mut self) {
        if self.comp_buf.capacity() > TLS_BUF_CAP_LIMIT {
            self.comp_buf = Vec::new();
        }
        if self.plain_buf.capacity() > TLS_BUF_CAP_LIMIT {
            self.plain_buf = Vec::new();
        }
    }
}

thread_local! {
    static SEAL_TLS: RefCell<SealTls> = const { RefCell::new(SealTls::new()) };
}

#[inline]
fn ensure_cipher<'a>(
    cached_key: &mut [u8; 32],
    cached: &'a mut Option<XChaCha20Poly1305>,
    key: &PairKey,
) -> &'a XChaCha20Poly1305 {
    let raw = key.seal_key();
    if cached.is_none() || *cached_key != *raw {
        *cached_key = *raw;
        *cached = Some(XChaCha20Poly1305::new(raw.into()));
    }
    cached.get_or_insert_with(|| XChaCha20Poly1305::new(raw.into()))
}

fn compress_with<'a>(
    compressor_slot: &mut Option<zstd::bulk::Compressor<'static>>,
    comp_buf: &'a mut Vec<u8>,
    content: &[u8],
) -> Option<&'a [u8]> {
    if content.len() <= ZSTD_MIN_GAIN {
        return None;
    }
    if compressor_slot.is_none() {
        *compressor_slot = zstd::bulk::Compressor::new(ZSTD_LEVEL).ok();
    }
    let compressor = compressor_slot.as_mut()?;
    // Strictly >= ZSTD_compressBound(n) for every n.
    let needed = content.len().saturating_add(content.len() >> 7).saturating_add(1024);
    if comp_buf.len() < needed {
        comp_buf.resize(needed, 0);
    }
    let written = compressor.compress_to_buffer(content, comp_buf.as_mut_slice()).ok()?;
    if written.saturating_add(ZSTD_MIN_GAIN) < content.len() {
        comp_buf.get(..written)
    } else {
        None
    }
}

fn cipher(key: &PairKey) -> XChaCha20Poly1305 {
    XChaCha20Poly1305::new(key.seal_key().into())
}

fn nonce(id: &ChunkId) -> XNonce {
    let mut n = [0u8; 24];
    if let Some(src) = id.get(..24) {
        n.copy_from_slice(src);
    }
    XNonce::from(n)
}

fn aad(id: &ChunkId) -> [u8; 33] {
    let mut out = [0u8; 33];
    if let Some((first, rest)) = out.split_first_mut() {
        *first = VERSION;
        rest.copy_from_slice(id);
    }
    out
}

fn encrypt_frame_with(c: &XChaCha20Poly1305, id: &ChunkId, codec: u8, body: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(body.len().saturating_add(OVERHEAD));
    out.push(VERSION);
    out.push(codec);
    out.extend_from_slice(body);
    let ad = aad(id);
    if let Some(msg) = out.get_mut(1..)
        && let Ok(tag) = c.encrypt_in_place_detached(&nonce(id), &ad, msg)
    {
        out.extend_from_slice(&tag);
        return out;
    }
    // XChaCha20-Poly1305 encryption only fails past 256 GiB, far above a chunk.
    vec![VERSION]
}

fn decrypt_into_with(
    c: &XChaCha20Poly1305,
    id: &ChunkId,
    sealed: &[u8],
    plain: &mut Vec<u8>,
) -> Result<()> {
    let (&version, body) = sealed.split_first().ok_or(Error::Malformed("sealed chunk"))?;
    if version != VERSION {
        return Err(Error::Version(version));
    }
    if sealed.len() > MAX_SEALED {
        return Err(Error::Malformed("sealed chunk size"));
    }
    let Some(ct_len) = body.len().checked_sub(TAG_LEN) else {
        return Err(Error::Seal);
    };
    let (ct, tag_bytes) = body.split_at_checked(ct_len).ok_or(Error::Seal)?;
    let tag_arr: [u8; TAG_LEN] = tag_bytes.try_into().map_err(|_| Error::Seal)?;
    plain.clear();
    plain.extend_from_slice(ct);
    let ad = aad(id);
    c.decrypt_in_place_detached(&nonce(id), &ad, plain, &Tag::from(tag_arr))
        .map_err(|_| Error::Seal)?;
    Ok(())
}

/// Decrypts a framed sealed chunk already stored inside `buf` in place (zero ciphertext copy),
/// returning the decrypted `[u8 codec][body]` slice.
fn decrypt_loaded_in_place<'a>(
    c: &XChaCha20Poly1305,
    id: &ChunkId,
    buf: &'a mut [u8],
) -> Result<&'a [u8]> {
    let total_len = buf.len();
    let (&mut version, body) = buf.split_first_mut().ok_or(Error::Malformed("sealed chunk"))?;
    if version != VERSION {
        return Err(Error::Version(version));
    }
    if total_len > MAX_SEALED {
        return Err(Error::Malformed("sealed chunk size"));
    }
    let Some(ct_len) = body.len().checked_sub(TAG_LEN) else {
        return Err(Error::Seal);
    };
    let (ct, tag_bytes) = body.split_at_mut_checked(ct_len).ok_or(Error::Seal)?;
    let tag_arr: [u8; TAG_LEN] = (*tag_bytes).try_into().map_err(|_| Error::Seal)?;
    let ad = aad(id);
    c.decrypt_in_place_detached(&nonce(id), &ad, ct, &Tag::from(tag_arr))
        .map_err(|_| Error::Seal)?;
    Ok(ct)
}

/// `content` sealed for the pair, and its id.
pub fn seal(key: &PairKey, content: &[u8]) -> (ChunkId, Vec<u8>) {
    let id = key.chunk_id(content);
    (id, seal_with_id(key, &id, content))
}

/// `content` sealed under the id the caller already computed (`key.chunk_id(content)`).
pub fn seal_with_id(key: &PairKey, id: &ChunkId, content: &[u8]) -> Vec<u8> {
    SEAL_TLS.with(|cell| {
        if let Ok(mut tls) = cell.try_borrow_mut() {
            let tls = &mut *tls;
            let c = ensure_cipher(&mut tls.cipher_key, &mut tls.cipher, key);
            let out = match compress_with(&mut tls.compressor, &mut tls.comp_buf, content) {
                Some(z) => encrypt_frame_with(c, id, CODEC_ZSTD, z),
                None => encrypt_frame_with(c, id, CODEC_RAW, content),
            };
            tls.trim_oversized();
            return out;
        }
        let c = cipher(key);
        match zstd::bulk::compress(content, ZSTD_LEVEL) {
            Ok(z) if z.len().saturating_add(ZSTD_MIN_GAIN) < content.len() => {
                encrypt_frame_with(&c, id, CODEC_ZSTD, &z)
            }
            _ => encrypt_frame_with(&c, id, CODEC_RAW, content),
        }
    })
}

fn with_opened<R>(
    key: &PairKey,
    id: &ChunkId,
    sealed: &[u8],
    f: impl FnOnce(&[u8]) -> Result<R>,
) -> Result<R> {
    SEAL_TLS.with(|cell| {
        if let Ok(mut tls) = cell.try_borrow_mut() {
            let tls = &mut *tls;
            let c = ensure_cipher(&mut tls.cipher_key, &mut tls.cipher, key);
            decrypt_into_with(c, id, sealed, &mut tls.plain_buf)?;
            let (&codec, enc) = tls.plain_buf.split_first().ok_or(Error::Seal)?;
            let res = match codec {
                CODEC_RAW => {
                    if key.chunk_id(enc) != *id {
                        Err(Error::Seal)
                    } else {
                        f(enc)
                    }
                }
                CODEC_ZSTD => {
                    if tls.decompressor.is_none() {
                        tls.decompressor = zstd::bulk::Decompressor::new().ok();
                    }
                    let decompressor = tls.decompressor.as_mut().ok_or(Error::Seal)?;
                    if tls.decomp_buf.len() < crate::cdc::MAX {
                        tls.decomp_buf.resize(crate::cdc::MAX, 0);
                    }
                    let written = decompressor
                        .decompress_to_buffer(enc, tls.decomp_buf.as_mut_slice())
                        .map_err(|_| Error::Seal)?;
                    let slice = tls.decomp_buf.get(..written).ok_or(Error::Seal)?;
                    if key.chunk_id(slice) != *id { Err(Error::Seal) } else { f(slice) }
                }
                _ => Err(Error::Seal),
            };
            tls.trim_oversized();
            return res;
        }
        let mut plain = Vec::new();
        let c = cipher(key);
        decrypt_into_with(&c, id, sealed, &mut plain)?;
        let (&codec, enc) = plain.split_first().ok_or(Error::Seal)?;
        let owned;
        let slice = match codec {
            CODEC_RAW => enc,
            CODEC_ZSTD => {
                owned = zstd::bulk::decompress(enc, crate::cdc::MAX).map_err(|_| Error::Seal)?;
                owned.as_slice()
            }
            _ => return Err(Error::Seal),
        };
        if key.chunk_id(slice) != *id {
            return Err(Error::Seal);
        }
        f(slice)
    })
}

/// The content of the sealed chunk `sealed` filed under `id`, checked against `id`.
pub fn open(key: &PairKey, id: &ChunkId, sealed: &[u8]) -> Result<Vec<u8>> {
    with_opened(key, id, sealed, |content| Ok(content.to_vec()))
}

/// Loads `id` from `store` into TLS scratch, decrypts in place, and appends verified plaintext
/// directly into `out` (zero per-chunk `Vec` alloc and zero intermediate zstd decompression copy).
pub(crate) fn open_from_store_into(
    key: &PairKey,
    id: &ChunkId,
    store: &dyn Store,
    expected_len: usize,
    out: &mut Vec<u8>,
) -> Result<()> {
    SEAL_TLS.with(|cell| {
        if let Ok(mut tls) = cell.try_borrow_mut() {
            let tls = &mut *tls;
            if !store.get_into(id, &mut tls.plain_buf)? {
                return Err(Error::Missing(*id));
            }
            let c = ensure_cipher(&mut tls.cipher_key, &mut tls.cipher, key);
            let plain = decrypt_loaded_in_place(c, id, &mut tls.plain_buf)?;
            let (&codec, enc) = plain.split_first().ok_or(Error::Seal)?;
            let res = match codec {
                CODEC_RAW => {
                    if enc.len() != expected_len || key.chunk_id(enc) != *id {
                        Err(Error::Seal)
                    } else {
                        out.extend_from_slice(enc);
                        Ok(())
                    }
                }
                CODEC_ZSTD => {
                    if expected_len > crate::cdc::MAX {
                        Err(Error::Seal)
                    } else {
                        if tls.decompressor.is_none() {
                            tls.decompressor = zstd::bulk::Decompressor::new().ok();
                        }
                        let decompressor = tls.decompressor.as_mut().ok_or(Error::Seal)?;
                        if tls.decomp_buf.len() < expected_len {
                            tls.decomp_buf.resize(expected_len, 0);
                        }
                        let dst = tls.decomp_buf.get_mut(..expected_len).ok_or(Error::Seal)?;
                        match decompressor.decompress_to_buffer(enc, dst) {
                            Ok(written)
                                if written == expected_len
                                    && dst
                                        .get(..written)
                                        .is_some_and(|slice| key.chunk_id(slice) == *id) =>
                            {
                                if let Some(slice) = dst.get(..written) {
                                    out.extend_from_slice(slice);
                                    Ok(())
                                } else {
                                    Err(Error::Seal)
                                }
                            }
                            _ => Err(Error::Seal),
                        }
                    }
                }
                _ => Err(Error::Seal),
            };
            tls.trim_oversized();
            return res;
        }
        let mut sealed = Vec::new();
        if !store.get_into(id, &mut sealed)? {
            return Err(Error::Missing(*id));
        }
        let c = cipher(key);
        let plain = decrypt_loaded_in_place(&c, id, &mut sealed)?;
        let (&codec, enc) = plain.split_first().ok_or(Error::Seal)?;
        match codec {
            CODEC_RAW => {
                if enc.len() != expected_len || key.chunk_id(enc) != *id {
                    return Err(Error::Seal);
                }
                out.extend_from_slice(enc);
                Ok(())
            }
            CODEC_ZSTD => {
                let owned =
                    zstd::bulk::decompress(enc, crate::cdc::MAX).map_err(|_| Error::Seal)?;
                if owned.len() != expected_len || key.chunk_id(&owned) != *id {
                    return Err(Error::Seal);
                }
                out.extend_from_slice(&owned);
                Ok(())
            }
            _ => Err(Error::Seal),
        }
    })
}

/// Verifies `sealed` opens to `id` with length `expected_len` without allocating a content buffer.
pub(crate) fn verify(
    key: &PairKey,
    id: &ChunkId,
    sealed: &[u8],
    expected_len: usize,
) -> Result<()> {
    with_opened(key, id, sealed, |content| {
        if content.len() != expected_len {
            return Err(Error::Seal);
        }
        Ok(())
    })
}

#[cfg(test)]
#[path = "seal_tests.rs"]
mod tests;
