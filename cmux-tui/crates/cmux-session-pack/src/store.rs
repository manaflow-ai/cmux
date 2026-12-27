//! The chunk store: `<root>/chunks/<aa>/<id>` and `<root>/sessions/<name>.json`.
//!
//! A chunk file is `[codec][kind][length before compression, u32 LE]` and then the bytes, zstd
//! (codec 1) or as they are (codec 0, when zstd gained nothing: a PNG). Its id is
//! BLAKE3(kind, bytes before compression). A chunk is written beside its name and renamed into
//! place, and never changed after.

use crate::Result;
use std::ffi::OsString;
use std::fs;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// A chunk's id.
pub type Id = [u8; 32];

/// An events chunk.
pub const KIND_EVENTS: u8 = b'E';
/// A blobs chunk.
pub const KIND_BLOBS: u8 = b'B';
/// A blob table chunk.
pub const KIND_TABLE: u8 = b'T';

const CODEC_RAW: u8 = 0;
const CODEC_ZSTD: u8 = 1;
const HEADER: usize = 6;
/// The largest uncompressed chunk this crate will encode or decode.
///
/// This is also the upper bound passed to zstd when a received chunk declares its
/// expanded size.  Bundle and peer readers apply a corresponding bound to the
/// stored representation before allocating it.
pub(crate) const MAX_CHUNK_BYTES: usize = 256 << 20;
pub(crate) const MAX_STORED_CHUNK_BYTES: usize = MAX_CHUNK_BYTES + HEADER;
/// zstd's window is 8 MiB at level 19; a chunk larger than that (one huge line) gets a window
/// that covers it, up to the 128 MiB every decoder accepts.
const WINDOW_DEFAULT: usize = 8 << 20;

const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn hex_bytes(id: &Id) -> [u8; 64] {
    let mut out = [0u8; 64];
    for (slot, &b) in out.chunks_exact_mut(2).zip(id.iter()) {
        if let [hi, lo] = slot {
            *hi = HEX_DIGITS.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
            *lo = HEX_DIGITS.get(usize::from(b & 15)).copied().unwrap_or(b'0');
        }
    }
    out
}

/// An id as 64 hex digits.
pub fn hex(id: &Id) -> String {
    let bytes = hex_bytes(id);
    String::from_utf8(bytes.to_vec()).unwrap_or_default()
}

/// The id 64 hex digits name.
pub fn unhex(s: &str) -> Result<Id> {
    let b = s.as_bytes();
    if b.len() != 64 {
        return Err(format!("chunk id {s:?} is not 64 hex digits").into());
    }
    let mut id = [0u8; 32];
    for (slot, [hi, lo]) in id.iter_mut().zip(b.as_chunks::<2>().0) {
        let digit = |c: u8| match c {
            b'0'..=b'9' => Ok(c - b'0'),
            b'a'..=b'f' => Ok(c - b'a' + 10),
            _ => Err(format!("chunk id {s:?} is not 64 hex digits")),
        };
        *slot = digit(*hi)? << 4 | digit(*lo)?;
    }
    Ok(id)
}

/// The id of a chunk of `kind` holding `payload`.
pub fn chunk_id(kind: u8, payload: &[u8]) -> Id {
    let mut h = blake3::Hasher::new();
    h.update(&[kind]);
    h.update(payload);
    *h.finalize().as_bytes()
}

const ZSTD_POOL_CAP: usize = 16;

struct CachedCompressor {
    level: i32,
    window_log: u32,
    compressor: zstd::bulk::Compressor<'static>,
    scratch: Vec<u8>,
}

static COMPRESSOR_POOL: Mutex<Vec<CachedCompressor>> = Mutex::new(Vec::new());
static DECOMPRESSOR_POOL: Mutex<Vec<zstd::bulk::Decompressor<'static>>> = Mutex::new(Vec::new());

fn take_compressor(level: i32, window_log: u32) -> Result<CachedCompressor> {
    if let Ok(mut pool) = COMPRESSOR_POOL.lock()
        && let Some(pos) = pool.iter().position(|c| c.level == level && c.window_log == window_log)
    {
        return Ok(pool.swap_remove(pos));
    }
    let mut c = zstd::bulk::Compressor::new(level)?;
    if window_log > 0 {
        c.set_parameter(zstd::zstd_safe::CParameter::WindowLog(window_log))?;
        c.set_parameter(zstd::zstd_safe::CParameter::EnableLongDistanceMatching(true))?;
    }
    Ok(CachedCompressor { level, window_log, compressor: c, scratch: Vec::new() })
}

fn return_compressor(mut c: CachedCompressor) {
    if c.scratch.capacity() > (4 << 20) {
        c.scratch = Vec::new();
    }
    if let Ok(mut pool) = COMPRESSOR_POOL.lock()
        && pool.len() < ZSTD_POOL_CAP
    {
        pool.push(c);
    }
}

fn take_decompressor() -> Result<zstd::bulk::Decompressor<'static>> {
    if let Ok(mut pool) = DECOMPRESSOR_POOL.lock()
        && let Some(dec) = pool.pop()
    {
        return Ok(dec);
    }
    let mut dec = zstd::bulk::Decompressor::new()?;
    dec.set_parameter(zstd::zstd_safe::DParameter::WindowLogMax(27))?;
    Ok(dec)
}

fn return_decompressor(dec: zstd::bulk::Decompressor<'static>) {
    if let Ok(mut pool) = DECOMPRESSOR_POOL.lock()
        && pool.len() < ZSTD_POOL_CAP
    {
        pool.push(dec);
    }
}

/// A chunk as its file holds it: header and compressed bytes.
pub fn encode_chunk(kind: u8, payload: &[u8], level: i32) -> Result<Vec<u8>> {
    if payload.len() > MAX_CHUNK_BYTES {
        return Err(format!(
            "a chunk of {} bytes is over the {} byte chunk limit",
            payload.len(),
            MAX_CHUNK_BYTES
        )
        .into());
    }
    let len = u32::try_from(payload.len()).map_err(|_| {
        format!("a chunk of {} bytes is over the 4 GiB a chunk holds", payload.len())
    })?;
    let want_window_log = if payload.len() > WINDOW_DEFAULT {
        (usize::BITS - (payload.len() - 1).leading_zeros()).min(27)
    } else {
        0
    };

    let len_bytes = len.to_le_bytes();
    let mut cached = take_compressor(level, want_window_log)?;
    let bound = zstd::zstd_safe::compress_bound(payload.len());
    if cached.scratch.len() < bound {
        cached.scratch.resize(bound, 0);
    }
    let res = (|| -> Result<Vec<u8>> {
        let dst = cached.scratch.get_mut(..bound).ok_or("scratch buffer too short")?;
        let z_len = cached.compressor.compress_to_buffer(payload, dst)?;
        let (codec, body) = if z_len < payload.len() {
            (CODEC_ZSTD, cached.scratch.get(..z_len).ok_or("compressed slice out of bounds")?)
        } else {
            (CODEC_RAW, payload)
        };
        let mut out = Vec::with_capacity(HEADER + body.len());
        out.push(codec);
        out.push(kind);
        out.extend_from_slice(&len_bytes);
        out.extend_from_slice(body);
        Ok(out)
    })();
    return_compressor(cached);
    res
}

fn decode_zstd_streaming(body: &[u8], len: usize) -> Result<Vec<u8>> {
    let mut d = zstd::stream::read::Decoder::new(body)?;
    d.window_log_max(27)?;
    let mut payload = Vec::with_capacity(len.min(64 << 10));
    (&mut d).take(len as u64).read_to_end(&mut payload)?;
    if payload.len() != len || d.read(&mut [0u8; 1])? != 0 {
        return Err(format!("a zstd chunk does not expand to its declared {len} bytes").into());
    }
    Ok(payload)
}

/// A chunk file's kind and its bytes before compression.
pub fn decode_chunk(file: &[u8]) -> Result<(u8, Vec<u8>)> {
    let &[codec, kind, a, b, c, d, ref body @ ..] = file else {
        return Err("a chunk file is shorter than its header".into());
    };
    if file.len() > MAX_STORED_CHUNK_BYTES {
        return Err(format!(
            "a chunk file of {} bytes is over the {} byte chunk limit",
            file.len(),
            MAX_STORED_CHUNK_BYTES
        )
        .into());
    }
    let len = u32::from_le_bytes([a, b, c, d]) as usize;
    if len > MAX_CHUNK_BYTES {
        return Err(format!(
            "a chunk expands to {len} bytes, over the {MAX_CHUNK_BYTES} byte chunk limit"
        )
        .into());
    }
    let payload = match codec {
        CODEC_RAW => {
            if body.len() != len {
                return Err(format!("a raw chunk says {len} bytes and holds {}", body.len()).into());
            }
            body.to_vec()
        }
        CODEC_ZSTD => {
            // Fast path for single-frame bulk chunks (100% of `encode_chunk` output):
            // verify exact frame content size and no trailing bytes in O(1), then
            // decompress in one shot with a reused thread-local `ZSTD_DCtx`.
            let single_frame_exact = zstd::zstd_safe::get_frame_content_size(body).ok().flatten()
                == Some(len as u64)
                && zstd::zstd_safe::find_frame_compressed_size(body) == Ok(body.len());
            if single_frame_exact {
                {
                    let mut dec = take_decompressor()?;
                    let res = dec.decompress(body, len);
                    return_decompressor(dec);
                    let payload = res?;
                    if payload.len() != len {
                        return Err(format!(
                            "a zstd chunk does not expand to its declared {len} bytes"
                        )
                        .into());
                    }
                    payload
                }
            } else {
                decode_zstd_streaming(body, len)?
            }
        }
        other => {
            return Err(
                format!("a chunk file has codec {other}, which this build does not read").into()
            );
        }
    };
    if payload.len() != len {
        return Err(format!("a chunk file says {len} bytes and holds {}", payload.len()).into());
    }
    Ok((kind, payload))
}

/// How the error for a chunk the store lacks starts; the chunk's id follows it.
pub const MISSING: &str = "this store lacks chunk ";

/// A store's folder.
#[derive(Debug, Clone)]
pub struct Store {
    root: PathBuf,
}

impl Store {
    /// The store in `root` (made by the first write).
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// The store's folder.
    pub fn root(&self) -> &Path {
        &self.root
    }

    fn chunk_path(&self, id: &Id) -> PathBuf {
        let hex_arr = hex_bytes(id);
        let hex_str = std::str::from_utf8(&hex_arr).unwrap_or_default();
        let shard = hex_str.get(..2).unwrap_or_default();
        let sep = std::path::MAIN_SEPARATOR_STR;
        let root_os = self.root.as_os_str();
        let mut buf = OsString::with_capacity(root_os.len() + 76);
        buf.push(root_os);
        if !root_os.as_encoded_bytes().ends_with(sep.as_bytes()) {
            buf.push(sep);
        }
        buf.push("chunks");
        buf.push(sep);
        buf.push(shard);
        buf.push(sep);
        buf.push(hex_str);
        PathBuf::from(buf)
    }

    /// Single-stat check for whether `id` is present and its stored file length.
    pub(crate) fn stored_len_if_present(&self, id: &Id) -> Result<Option<u64>> {
        let path = self.chunk_path(id);
        match fs::metadata(&path) {
            Ok(meta) if meta.is_file() => Ok(Some(meta.len())),
            Ok(_) => Ok(None),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(format!("{}: {e}", path.display()).into()),
        }
    }

    /// Writes a chunk file directly without re-stating its destination (caller already checked).
    /// Skips per-chunk `sync_data()`: chunks are content-addressed and unreferenced until
    /// `Manifest::save` commits and syncs the manifest.
    pub(crate) fn put_stored_new(&self, id: &Id, file: &[u8]) -> Result<()> {
        write_atomic_mode(&self.chunk_path(id), file, false)
    }

    /// Where `name`'s manifest is.
    pub fn manifest_path(&self, name: &str) -> PathBuf {
        self.root.join("sessions").join(format!("{name}.json"))
    }

    /// Whether the store holds chunk `id`.
    pub fn has(&self, id: &Id) -> bool {
        self.chunk_path(id).is_file()
    }

    /// The size of chunk `id`'s file.
    pub fn stored_len(&self, id: &Id) -> Result<u64> {
        let path = self.chunk_path(id);
        Ok(fs::metadata(&path).map_err(|e| format!("{}: {e}", path.display()))?.len())
    }

    /// Chunk `id`'s file, as it is on disk.
    pub fn stored(&self, id: &Id) -> Result<Vec<u8>> {
        let path = self.chunk_path(id);
        fs::read(&path).map_err(|e| match e.kind() {
            // A store that began from a session's tail lacks older chunks until it asks for them.
            std::io::ErrorKind::NotFound => format!("{MISSING}{}", hex(id)).into(),
            _ => format!("{}: {e}", path.display()).into(),
        })
    }

    /// Chunk `id`'s bytes before compression.
    pub fn get(&self, id: &Id) -> Result<Vec<u8>> {
        Ok(decode_chunk(&self.stored(id)?).map_err(|e| format!("chunk {}: {e}", hex(id)))?.1)
    }

    /// Writes a chunk file under `id` unless it is there. The caller made `file` from the bytes
    /// `id` names ([`encode_chunk`]) or checked it against them ([`decode_chunk`]).
    pub fn put_stored(&self, id: &Id, file: &[u8]) -> Result<()> {
        let path = self.chunk_path(id);
        if path.is_file() {
            return Ok(());
        }
        write_atomic(&path, file)
    }

    /// Whether the local file decodes to the requested content id. A torn or damaged
    /// file can be requested again when resuming a transfer.
    pub fn verified(&self, id: &Id) -> Result<bool> {
        let file = match fs::read(self.chunk_path(id)) {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(e) => return Err(e.into()),
        };
        Ok(decode_chunk(&file).is_ok_and(|(kind, bytes)| chunk_id(kind, &bytes) == *id))
    }

    /// Accepts a received file only under its content id. Replace any damaged local copy.
    pub fn receive(&self, id: &Id, file: &[u8]) -> Result<()> {
        let (kind, bytes) = decode_chunk(file)?;
        if chunk_id(kind, &bytes) != *id {
            return Err(format!("chunk {} does not hash to its id", hex(id)).into());
        }
        let path = self.chunk_path(id);
        if fs::read(&path).is_ok_and(|local| local == file) {
            return Ok(());
        }
        write_atomic(&path, file)
    }

    /// Every chunk id in the store.
    pub fn ids(&self) -> Result<Vec<Id>> {
        let mut out = Vec::new();
        let Ok(dirs) = fs::read_dir(self.root.join("chunks")) else { return Ok(out) };
        for dir in dirs {
            for f in fs::read_dir(dir?.path())? {
                if let Some(id) = f?.file_name().to_str().and_then(|n| unhex(n).ok()) {
                    out.push(id);
                }
            }
        }
        out.sort_unstable();
        Ok(out)
    }

    /// Removes every chunk no manifest in the store names whose file is older than `before`,
    /// and returns what went. A seal names the open tail's chunks and the next names new ones
    /// in their place, so without this the store keeps every tail it ever sealed. Nothing goes
    /// when a manifest cannot be read (its chunks cannot be told apart). The grace `before`
    /// leaves keeps a chunk a reader that loaded an older manifest may still ask for, and one a
    /// receive wrote before its manifest.
    pub fn sweep_unnamed(&self, before: std::time::SystemTime) -> Result<Swept> {
        self.sweep_unnamed_inner(before, None)
    }

    /// [`Self::sweep_unnamed`], reusing an already-loaded `known` manifest instead of re-reading
    /// and re-parsing its JSON from `sessions/<name>.json` (any other manifests in `sessions/` are
    /// still read from disk).
    pub fn sweep_unnamed_with_manifest(
        &self,
        before: std::time::SystemTime,
        known: &crate::Manifest,
    ) -> Result<Swept> {
        self.sweep_unnamed_inner(before, Some(known))
    }

    fn sweep_unnamed_inner(
        &self,
        before: std::time::SystemTime,
        known: Option<&crate::Manifest>,
    ) -> Result<Swept> {
        let initial_cap = known.map_or(0, |m| m.segments.len().saturating_mul(3));
        let mut named = std::collections::HashSet::with_capacity(initial_cap);
        let known_file = if let Some(manifest) = known {
            named.extend(manifest.chunk_ids()?);
            Some(format!("{}.json", manifest.name))
        } else {
            None
        };
        if let Ok(manifests) = fs::read_dir(self.root.join("sessions")) {
            for entry in manifests {
                let entry = entry?;
                if known_file
                    .as_deref()
                    .is_some_and(|k| entry.file_name().to_str() == Some(k))
                {
                    continue;
                }
                let path = entry.path();
                if path.extension().is_none_or(|e| e != "json") {
                    continue;
                }
                let bytes = fs::read(&path).map_err(|e| format!("{}: {e}", path.display()))?;
                let manifest = crate::Manifest::parse(&bytes)
                    .map_err(|e| format!("{}: {e}; nothing swept", path.display()))?;
                named.extend(manifest.chunk_ids()?);
            }
        }
        let mut swept = Swept::default();
        let Ok(dirs) = fs::read_dir(self.root.join("chunks")) else {
            return Ok(swept);
        };
        for dir in dirs {
            for f in fs::read_dir(dir?.path())? {
                let entry = f?;
                let Some(id) = entry.file_name().to_str().and_then(|n| unhex(n).ok()) else {
                    continue;
                };
                if named.contains(&id) {
                    continue;
                }
                let path = entry.path();
                let Ok(meta) = entry.metadata() else { continue };
                if meta.modified().is_ok_and(|m| m < before) && fs::remove_file(&path).is_ok() {
                    swept.chunks += 1;
                    swept.bytes += meta.len();
                }
            }
        }
        Ok(swept)
    }
}

/// What [`Store::sweep_unnamed`] removed.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Swept {
    pub chunks: u64,
    pub bytes: u64,
}

/// Writes `bytes` beside `path` and renames the file into place, so a reader sees the old file or
/// the whole new one.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    write_atomic_mode(path, bytes, true)
}

fn write_atomic_mode(path: &Path, bytes: &[u8], sync: bool) -> Result<()> {
    let dir = path.parent().ok_or("a path with no folder")?;
    let mut tmp = match tempfile::NamedTempFile::new_in(dir) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
            tempfile::NamedTempFile::new_in(dir)?
        }
        Err(e) => return Err(e.into()),
    };
    tmp.write_all(bytes)?;
    if sync {
        tmp.as_file().sync_data()?;
    }
    tmp.persist(path).map_err(|e| e.error)?;
    Ok(())
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;
