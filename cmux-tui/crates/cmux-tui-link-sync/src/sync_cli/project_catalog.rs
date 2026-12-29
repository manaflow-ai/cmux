//! Flat, immutable, disk-backed projection catalog.
//!
//! Each manifest entry occupies a fixed 64-byte record in an unlinked temporary file, with
//! component names and symlink targets stored in a companion string arena and synthesized files in
//! an unlinked byte file. Serving reads uses lock-free `FileExt::read_at` (`pread`) with a small
//! bounded directory-path cache, keeping long-lived helper RAM constant regardless of folder size.

use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufWriter, Write};
use std::os::unix::fs::{FileExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{PoisonError, RwLock};

use anyhow::Context as _;
use cmux_projection::link::Source;
use cmux_projection::manifest::{Entry, Kind, ROOT};
use cmux_projection::revision::EntrySource;
use cmux_projection::wire::{self, Part};
use serde::{Deserialize, Serialize};

use super::super::local;
use super::super::place;
use super::{mtime_ns, read_range};

const RECORD_BYTES: usize = 64;
const EXTRA_BYTES: usize = 16;
const STABLE_TRIES: u32 = 3;
const DIR_CACHE_LIMIT: usize = 2_048;
const RELIST_CACHE_LIMIT: usize = 16_384;

const KIND_FILE: u8 = 0;
const KIND_DIR: u8 = 1;
const KIND_LINK: u8 = 2;

pub(super) const SERVE_NONE: u8 = 0;
pub(super) const SERVE_ROOT: u8 = 1;
pub(super) const SERVE_ALT: u8 = 2;
pub(super) const SERVE_MADE: u8 = 3;

const FLAG_HAS_ID: u16 = 1 << 0;
const FLAG_KEPT_HOME: u16 = 1 << 1;

#[derive(Clone, Copy, Debug)]
struct DiskRecord {
    parent: u32,
    first_child: u32,
    children: u32,
    mode: u32,
    size: u64,
    mtime_ns: i64,
    ino: u64,
    name_off: u64,
    name_len: u16,
    manifest_kind: u8,
    serve_kind: u8,
    dev_idx: u16,
    flags: u16,
    extra: u64,
}

impl DiskRecord {
    fn encode(&self) -> [u8; RECORD_BYTES] {
        let words: [u64; 8] = [
            u64::from(self.parent) | (u64::from(self.first_child) << 32),
            u64::from(self.children) | (u64::from(self.mode) << 32),
            self.size,
            self.mtime_ns as u64,
            self.ino,
            self.name_off,
            u64::from(self.name_len)
                | (u64::from(self.manifest_kind) << 16)
                | (u64::from(self.serve_kind) << 24)
                | (u64::from(self.dev_idx) << 32)
                | (u64::from(self.flags) << 48),
            self.extra,
        ];
        let mut buf = [0u8; RECORD_BYTES];
        for (dst, word) in buf.chunks_exact_mut(8).zip(words) {
            dst.copy_from_slice(&word.to_le_bytes());
        }
        buf
    }

    fn decode(buf: &[u8; RECORD_BYTES]) -> Option<Self> {
        let &[c0, c1, c2, c3, c4, c5, c6, c7] = buf.as_chunks::<8>().0.first_chunk::<8>()?;
        let w0 = u64::from_le_bytes(c0);
        let w1 = u64::from_le_bytes(c1);
        let w2 = u64::from_le_bytes(c2);
        let w3 = u64::from_le_bytes(c3);
        let w4 = u64::from_le_bytes(c4);
        let w5 = u64::from_le_bytes(c5);
        let w6 = u64::from_le_bytes(c6);
        let w7 = u64::from_le_bytes(c7);
        Some(Self {
            parent: w0 as u32,
            first_child: (w0 >> 32) as u32,
            children: w1 as u32,
            mode: (w1 >> 32) as u32,
            size: w2,
            mtime_ns: w3 as i64,
            ino: w4,
            name_off: w5,
            name_len: w6 as u16,
            manifest_kind: (w6 >> 16) as u8,
            serve_kind: (w6 >> 24) as u8,
            dev_idx: (w6 >> 32) as u16,
            flags: (w6 >> 48) as u16,
            extra: w7,
        })
    }

    fn kind(&self) -> Option<Kind> {
        match self.manifest_kind {
            KIND_FILE => Some(Kind::File),
            KIND_DIR => Some(Kind::Dir),
            KIND_LINK => Some(Kind::Link),
            _ => None,
        }
    }

    fn is_kept_home(&self) -> bool {
        (self.flags & FLAG_KEPT_HOME) != 0
    }
}

pub(super) enum ServeOrigin<'a> {
    None,
    Root { dev: u64, ino: u64, has_id: bool },
    Alt { root_id: u32, sub_path: &'a str, dev: u64, ino: u64, has_id: bool },
    MadeBytes { offset: u64, len: u64 },
}

pub(super) struct CatalogWriter {
    records: BufWriter<File>,
    strings: BufWriter<File>,
    extras: BufWriter<File>,
    made_bytes: File,
    strings_len: u64,
    extras_count: u64,
    devs: Vec<u64>,
    alt_roots: Vec<PathBuf>,
    alt_root_identities: Vec<Option<(u64, u64)>>,
    root: PathBuf,
    root_identity: Option<(u64, u64)>,
    len: u32,
    kept_count: usize,
}

impl CatalogWriter {
    pub(super) fn new(
        root: &Path,
        made_bytes: File,
        alt_roots: Vec<PathBuf>,
    ) -> anyhow::Result<Self> {
        let root_identity = std::fs::metadata(root).ok().map(|meta| (meta.dev(), meta.ino()));
        let alt_root_identities = alt_roots
            .iter()
            .map(|dir| std::fs::metadata(dir).ok().map(|meta| (meta.dev(), meta.ino())))
            .collect();
        Ok(Self {
            records: BufWriter::with_capacity(256 * 1024, tempfile::tempfile()?),
            strings: BufWriter::with_capacity(256 * 1024, tempfile::tempfile()?),
            extras: BufWriter::with_capacity(64 * 1024, tempfile::tempfile()?),
            made_bytes,
            strings_len: 0,
            extras_count: 0,
            devs: Vec::new(),
            alt_roots,
            alt_root_identities,
            root: root.to_path_buf(),
            root_identity,
            len: 0,
            kept_count: 0,
        })
    }

    fn intern_dev(&mut self, dev: u64) -> anyhow::Result<u16> {
        if let Some(pos) = self.devs.iter().position(|existing| *existing == dev) {
            return Ok(u16::try_from(pos)?);
        }
        let pos = u16::try_from(self.devs.len())
            .context("too many distinct filesystem devices in projection")?;
        self.devs.push(dev);
        Ok(pos)
    }

    fn append_string(&mut self, text: &str) -> io::Result<(u64, u32)> {
        let off = self.strings_len;
        let bytes = text.as_bytes();
        self.strings.write_all(bytes)?;
        self.strings_len = self.strings_len.saturating_add(bytes.len() as u64);
        Ok((off, u32::try_from(bytes.len()).unwrap_or(u32::MAX)))
    }

    fn append_extra(&mut self, a: u64, b: u64) -> io::Result<u64> {
        let idx = self.extras_count;
        let mut buf = [0u8; EXTRA_BYTES];
        for (dst, word) in buf.chunks_exact_mut(8).zip([a, b]) {
            dst.copy_from_slice(&word.to_le_bytes());
        }
        self.extras.write_all(&buf)?;
        self.extras_count = self.extras_count.saturating_add(1);
        Ok(idx)
    }

    pub(super) fn push(
        &mut self,
        entry: &Entry,
        kept_home: bool,
        origin: ServeOrigin<'_>,
    ) -> anyhow::Result<()> {
        let (name_off, name_len_u32) = self.append_string(&entry.name)?;
        let name_len = u16::try_from(name_len_u32)?;
        let manifest_kind = match entry.kind {
            Kind::File => KIND_FILE,
            Kind::Dir => KIND_DIR,
            Kind::Link => KIND_LINK,
        };
        let mut flags = if kept_home { FLAG_KEPT_HOME } else { 0 };
        if kept_home {
            self.kept_count = self.kept_count.saturating_add(1);
        }
        let (serve_kind, dev_idx, ino, extra) = if entry.kind == Kind::Link {
            let link_packed = if let Some(target) = entry.link.as_deref() {
                let (off, len) = self.append_string(target)?;
                let len_u16 = u16::try_from(len)?;
                anyhow::ensure!(off < (1u64 << 48), "symlink arena exceeded 48-bit offset");
                (off << 16) | u64::from(len_u16)
            } else {
                0
            };
            (SERVE_NONE, u16::MAX, 0, link_packed)
        } else if kept_home || entry.kind != Kind::File {
            (SERVE_NONE, u16::MAX, 0, 0)
        } else {
            match origin {
                ServeOrigin::None => (SERVE_NONE, u16::MAX, 0, 0),
                ServeOrigin::Root { dev, ino, has_id } => {
                    let dev_idx = if has_id {
                        flags |= FLAG_HAS_ID;
                        self.intern_dev(dev)?
                    } else {
                        u16::MAX
                    };
                    (SERVE_ROOT, dev_idx, ino, 0)
                }
                ServeOrigin::Alt { root_id, sub_path, dev, ino, has_id } => {
                    let dev_idx = if has_id {
                        flags |= FLAG_HAS_ID;
                        self.intern_dev(dev)?
                    } else {
                        u16::MAX
                    };
                    let (sub_off, sub_len) = self.append_string(sub_path)?;
                    let head = (u64::from(root_id) << 32) | u64::from(sub_len);
                    let extra_idx = self.append_extra(head, sub_off)?;
                    (SERVE_ALT, dev_idx, ino, extra_idx)
                }
                ServeOrigin::MadeBytes { offset, len } => {
                    let extra_idx = self.append_extra(offset, len)?;
                    (SERVE_MADE, u16::MAX, 0, extra_idx)
                }
            }
        };
        let record = DiskRecord {
            parent: entry.parent,
            first_child: entry.first_child,
            children: entry.children,
            mode: entry.mode,
            size: entry.size,
            mtime_ns: entry.mtime_ns,
            ino,
            name_off,
            name_len,
            manifest_kind,
            serve_kind,
            dev_idx,
            flags,
            extra,
        };
        self.records.write_all(&record.encode())?;
        self.len = self.len.checked_add(1).context("catalog exceeded u32 entry count")?;
        Ok(())
    }

    pub(super) fn finish(mut self) -> anyhow::Result<Catalog> {
        self.records.flush()?;
        self.strings.flush()?;
        self.extras.flush()?;
        let records = self.records.into_inner().map_err(|err| err.into_error())?;
        let strings = self.strings.into_inner().map_err(|err| err.into_error())?;
        let extras = self.extras.into_inner().map_err(|err| err.into_error())?;
        Ok(Catalog {
            records,
            strings,
            extras,
            made_bytes: self.made_bytes,
            devs: self.devs,
            alt_roots: self.alt_roots,
            alt_root_identities: self.alt_root_identities,
            root: self.root,
            root_identity: self.root_identity,
            len: self.len,
            kept_count: self.kept_count,
            dir_cache: RwLock::new(HashMap::new()),
            relisted: RwLock::new(HashMap::new()),
            has_relisted: AtomicBool::new(false),
        })
    }
}

pub(in super::super) struct Catalog {
    records: File,
    strings: File,
    extras: File,
    made_bytes: File,
    devs: Vec<u64>,
    alt_roots: Vec<PathBuf>,
    alt_root_identities: Vec<Option<(u64, u64)>>,
    root: PathBuf,
    root_identity: Option<(u64, u64)>,
    len: u32,
    kept_count: usize,
    dir_cache: RwLock<HashMap<u32, String>>,
    relisted: RwLock<HashMap<u32, (u64, u64)>>,
    has_relisted: AtomicBool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct CatalogMeta {
    pub devs: Vec<u64>,
    pub alt_roots: Vec<PathBuf>,
    pub alt_root_identities: Vec<Option<(u64, u64)>>,
    pub root_identity: Option<(u64, u64)>,
    pub len: u32,
    pub kept_count: usize,
}

impl Catalog {
    pub(super) fn len(&self) -> usize {
        self.len as usize
    }

    pub(super) fn kept_count(&self) -> usize {
        self.kept_count
    }

    /// Streams the catalog's immutable backing files into `dir` without loading them into RAM.
    /// Any temporary `carry_dir` referenced by `alt_roots` is copied into `dir/alt-<idx>` so the
    /// persisted catalog remains self-contained after the builder's `CarryFiles` drops.
    pub(super) fn persist_to(
        &self,
        dir: &Path,
        carry_dir: Option<&Path>,
    ) -> anyhow::Result<CatalogMeta> {
        copy_fd_to(&self.records, &dir.join("catalog.records"))?;
        copy_fd_to(&self.strings, &dir.join("catalog.strings"))?;
        copy_fd_to(&self.extras, &dir.join("catalog.extras"))?;
        copy_fd_to(&self.made_bytes, &dir.join("catalog.made"))?;
        let mut alt_roots = Vec::with_capacity(self.alt_roots.len());
        let mut alt_root_identities = Vec::with_capacity(self.alt_root_identities.len());
        for (idx, alt) in self.alt_roots.iter().enumerate() {
            if carry_dir.is_some_and(|carry| carry == alt.as_path()) {
                let dst = dir.join(format!("alt-{idx}"));
                std::fs::create_dir_all(&dst)?;
                for name in ["carry.base", "carry.pack"] {
                    let src = alt.join(name);
                    if src.is_file() {
                        std::fs::copy(&src, dst.join(name))?;
                    }
                }
                let id = std::fs::metadata(&dst).ok().map(|meta| (meta.dev(), meta.ino()));
                alt_roots.push(dst);
                alt_root_identities.push(id);
            } else {
                alt_roots.push(alt.clone());
                alt_root_identities.push(self.alt_root_identities.get(idx).copied().flatten());
            }
        }
        Ok(CatalogMeta {
            devs: self.devs.clone(),
            alt_roots,
            alt_root_identities,
            root_identity: self.root_identity,
            len: self.len,
            kept_count: self.kept_count,
        })
    }

    /// Reopens a previously persisted catalog from `dir` for `root`.
    pub(super) fn open_cached(root: &Path, dir: &Path, meta: CatalogMeta) -> anyhow::Result<Self> {
        let current_root_id = std::fs::metadata(root).ok().map(|m| (m.dev(), m.ino()));
        anyhow::ensure!(
            current_root_id == meta.root_identity,
            "cached catalog root identity changed"
        );
        for (alt, expected) in meta.alt_roots.iter().zip(meta.alt_root_identities.iter()) {
            let cur = std::fs::metadata(alt).ok().map(|m| (m.dev(), m.ino()));
            anyhow::ensure!(cur == *expected, "cached catalog alt root changed");
        }
        let records = File::open(dir.join("catalog.records"))?;
        let strings = File::open(dir.join("catalog.strings"))?;
        let extras = File::open(dir.join("catalog.extras"))?;
        let made_bytes = File::open(dir.join("catalog.made"))?;
        let expected_records_len = u64::from(meta.len).saturating_mul(RECORD_BYTES as u64);
        anyhow::ensure!(
            records.metadata()?.len() == expected_records_len,
            "cached catalog records size mismatch"
        );
        Ok(Self {
            records,
            strings,
            extras,
            made_bytes,
            devs: meta.devs,
            alt_roots: meta.alt_roots,
            alt_root_identities: meta.alt_root_identities,
            root: root.to_path_buf(),
            root_identity: meta.root_identity,
            len: meta.len,
            kept_count: meta.kept_count,
            dir_cache: RwLock::new(HashMap::new()),
            relisted: RwLock::new(HashMap::new()),
            has_relisted: AtomicBool::new(false),
        })
    }

    fn read_record(&self, index: u32) -> io::Result<Option<DiskRecord>> {
        if index >= self.len {
            return Ok(None);
        }
        let mut buf = [0u8; RECORD_BYTES];
        read_exact_at(
            &self.records,
            &mut buf,
            u64::from(index).saturating_mul(RECORD_BYTES as u64),
        )?;
        DiskRecord::decode(&buf)
            .map(Some)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "corrupt catalog record"))
    }

    fn read_string(&self, off: u64, len: usize) -> io::Result<String> {
        if len == 0 {
            return Ok(String::new());
        }
        let mut bytes = vec![0u8; len];
        read_exact_at(&self.strings, &mut bytes, off)?;
        String::from_utf8(bytes)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "non-utf8 catalog string"))
    }

    fn append_string_into(&self, off: u64, len: usize, out: &mut String) -> io::Result<()> {
        if len == 0 {
            return Ok(());
        }
        let mut stack = [0u8; 256];
        if let Some(slot) = stack.get_mut(..len) {
            read_exact_at(&self.strings, slot, off)?;
            let text = std::str::from_utf8(slot).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidData, "non-utf8 catalog string")
            })?;
            out.push_str(text);
            return Ok(());
        }
        let text = self.read_string(off, len)?;
        out.push_str(&text);
        Ok(())
    }

    fn read_extra(&self, idx: u64) -> io::Result<(u64, u64)> {
        let mut buf = [0u8; EXTRA_BYTES];
        read_exact_at(&self.extras, &mut buf, idx.saturating_mul(EXTRA_BYTES as u64))?;
        let &[c0, c1] = buf
            .as_chunks::<8>()
            .0
            .first_chunk::<2>()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short extra record"))?;
        Ok((u64::from_le_bytes(c0), u64::from_le_bytes(c1)))
    }

    pub(in super::super) fn entry(&self, index: u32) -> io::Result<Option<Entry>> {
        let Some(rec) = self.read_record(index)? else {
            return Ok(None);
        };
        let Some(kind) = rec.kind() else {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "bad entry kind"));
        };
        let name = self.read_string(rec.name_off, usize::from(rec.name_len))?;
        let link = if kind == Kind::Link {
            let link_len = (rec.extra & 0xffff) as usize;
            let link_off = rec.extra >> 16;
            Some(self.read_string(link_off, link_len)?)
        } else {
            None
        };
        Ok(Some(Entry {
            name,
            parent: rec.parent,
            kind,
            mode: rec.mode,
            size: rec.size,
            mtime_ns: rec.mtime_ns,
            first_child: rec.first_child,
            children: rec.children,
            link,
        }))
    }

    pub(in super::super) fn is_kept_home(&self, index: u32) -> bool {
        self.read_record(index).ok().flatten().is_some_and(|rec| rec.is_kept_home())
    }

    pub(super) fn lookup(&self, parent: u32, target: &str) -> Option<u32> {
        const BATCH_RECS: usize = 32;
        const BATCH_STR_BYTES: usize = 4096;

        let folder = self.read_record(parent).ok()??;
        if folder.manifest_kind != KIND_DIR || folder.children == 0 {
            return None;
        }
        let mut name_buf = [0u8; 256];
        let mut lo = 0u32;
        let mut hi = folder.children;
        while hi.saturating_sub(lo) > BATCH_RECS as u32 {
            let mid = lo.saturating_add(hi.saturating_sub(lo) / 2);
            let child_idx = folder.first_child.checked_add(mid)?;
            let child = self.read_record(child_idx).ok()??;
            let name_len = usize::from(child.name_len);
            let ord = if let Some(slot) = name_buf.get_mut(..name_len) {
                read_exact_at(&self.strings, slot, child.name_off).ok()?;
                std::str::from_utf8(slot).ok()?.cmp(target)
            } else {
                let name = self.read_string(child.name_off, name_len).ok()?;
                name.as_str().cmp(target)
            };
            match ord {
                std::cmp::Ordering::Equal => return Some(child_idx),
                std::cmp::Ordering::Less => lo = mid.saturating_add(1),
                std::cmp::Ordering::Greater => hi = mid,
            }
        }
        let count = usize::try_from(hi.saturating_sub(lo)).ok()?;
        if count == 0 {
            return None;
        }
        let base_idx = folder.first_child.checked_add(lo)?;
        let last_idx = base_idx.checked_add(u32::try_from(count).ok()?)?;
        if last_idx > self.len {
            return None;
        }
        let rec_bytes = count.checked_mul(RECORD_BYTES)?;
        let mut rec_buf = [0u8; BATCH_RECS * RECORD_BYTES];
        let rec_slice = rec_buf.get_mut(..rec_bytes)?;
        read_exact_at(
            &self.records,
            rec_slice,
            u64::from(base_idx).saturating_mul(RECORD_BYTES as u64),
        )
        .ok()?;

        // Try a single batched pread of the string arena covering the remaining window.
        let first_rec = DiskRecord::decode(rec_slice.first_chunk::<RECORD_BYTES>()?)?;
        let last_off = count.saturating_sub(1).saturating_mul(RECORD_BYTES);
        let last_rec = DiskRecord::decode(
            rec_slice.get(last_off..last_off.saturating_add(RECORD_BYTES))?.try_into().ok()?,
        )?;
        let mut str_buf = [0u8; BATCH_STR_BYTES];
        let str_window: Option<(u64, &[u8])> = last_rec
            .name_off
            .checked_add(u64::from(last_rec.name_len))
            .and_then(|end| end.checked_sub(first_rec.name_off))
            .and_then(|span| usize::try_from(span).ok())
            .filter(|&span| span > 0 && span <= BATCH_STR_BYTES)
            .and_then(|span| {
                let slot = str_buf.get_mut(..span)?;
                read_exact_at(&self.strings, slot, first_rec.name_off).ok()?;
                Some((first_rec.name_off, &*slot))
            });

        let mut wlo = 0usize;
        let mut whi = count;
        while wlo < whi {
            let mid = wlo.saturating_add(whi.saturating_sub(wlo) / 2);
            let off = mid.saturating_mul(RECORD_BYTES);
            let rec_chunk: &[u8; RECORD_BYTES] =
                rec_slice.get(off..off.saturating_add(RECORD_BYTES))?.try_into().ok()?;
            let child = DiskRecord::decode(rec_chunk)?;
            let name_len = usize::from(child.name_len);
            let from_window = str_window.and_then(|(base_off, data)| {
                let rel = usize::try_from(child.name_off.checked_sub(base_off)?).ok()?;
                data.get(rel..rel.checked_add(name_len)?)
            });
            let ord = if let Some(bytes) = from_window {
                std::str::from_utf8(bytes).ok()?.cmp(target)
            } else if let Some(slot) = name_buf.get_mut(..name_len) {
                read_exact_at(&self.strings, slot, child.name_off).ok()?;
                std::str::from_utf8(slot).ok()?.cmp(target)
            } else {
                let name = self.read_string(child.name_off, name_len).ok()?;
                name.as_str().cmp(target)
            };
            match ord {
                std::cmp::Ordering::Equal => {
                    return base_idx.checked_add(u32::try_from(mid).ok()?);
                }
                std::cmp::Ordering::Less => wlo = mid.saturating_add(1),
                std::cmp::Ordering::Greater => whi = mid,
            }
        }
        None
    }
    pub(in super::super) fn resolve(&self, path: &str) -> Option<u32> {
        let mut at = ROOT;
        for name in path.split('/').filter(|name| !name.is_empty() && *name != ".") {
            at = self.lookup(at, name)?;
        }
        Some(at)
    }

    pub(in super::super) fn path_of(&self, index: u32) -> io::Result<String> {
        if index == ROOT {
            return Ok(String::new());
        }
        let Some(rec) = self.read_record(index)? else {
            return Ok(String::new());
        };
        let name_len = usize::from(rec.name_len);
        if rec.parent == ROOT {
            return self.read_string(rec.name_off, name_len);
        }
        let cached_prefix = {
            let cache = self.dir_cache.read().unwrap_or_else(PoisonError::into_inner);
            cache.get(&rec.parent).map(|parent| {
                let cap = if parent.is_empty() {
                    name_len
                } else {
                    parent.len().saturating_add(1).saturating_add(name_len)
                };
                let mut out = String::with_capacity(cap);
                if !parent.is_empty() {
                    out.push_str(parent);
                    out.push('/');
                }
                out
            })
        };
        let mut out = match cached_prefix {
            Some(buf) => buf,
            None => {
                let mut parent = self.dir_path(rec.parent)?;
                if parent.is_empty() {
                    return self.read_string(rec.name_off, name_len);
                }
                parent.reserve(name_len.saturating_add(1));
                parent.push('/');
                parent
            }
        };
        self.append_string_into(rec.name_off, name_len, &mut out)?;
        Ok(out)
    }

    fn dir_path(&self, dir_index: u32) -> io::Result<String> {
        if dir_index == ROOT {
            return Ok(String::new());
        }
        if let Some(hit) =
            self.dir_cache.read().unwrap_or_else(PoisonError::into_inner).get(&dir_index).cloned()
        {
            return Ok(hit);
        }
        let mut parts: Vec<(u64, usize)> = Vec::new();
        let mut extra_bytes = 0usize;
        let mut at = dir_index;
        let mut prefix = String::new();
        let mut first = true;
        while at != ROOT {
            if !first
                && let Some(hit) =
                    self.dir_cache.read().unwrap_or_else(PoisonError::into_inner).get(&at).cloned()
            {
                prefix = hit;
                break;
            }
            first = false;
            let Some(rec) = self.read_record(at)? else { break };
            let len = usize::from(rec.name_len);
            extra_bytes = extra_bytes.saturating_add(len).saturating_add(1);
            parts.push((rec.name_off, len));
            at = rec.parent;
        }
        let mut full = prefix;
        full.reserve(extra_bytes);
        for (off, len) in parts.into_iter().rev() {
            if !full.is_empty() {
                full.push('/');
            }
            self.append_string_into(off, len, &mut full)?;
        }
        let mut cache = self.dir_cache.write().unwrap_or_else(PoisonError::into_inner);
        if cache.len() >= DIR_CACHE_LIMIT {
            cache.clear();
        }
        cache.insert(dir_index, full.clone());
        Ok(full)
    }

    fn identity_of(&self, index: u32, rec: &DiskRecord) -> Option<(u64, u64)> {
        if self.has_relisted.load(Ordering::Acquire)
            && let Some(&updated) =
                self.relisted.read().unwrap_or_else(PoisonError::into_inner).get(&index)
        {
            return Some(updated);
        }
        if (rec.flags & FLAG_HAS_ID) == 0 {
            return None;
        }
        let dev = self.devs.get(usize::from(rec.dev_idx)).copied()?;
        Some((dev, rec.ino))
    }

    fn record_relist(&self, index: u32, identity: (u64, u64)) {
        let mut cache = self.relisted.write().unwrap_or_else(PoisonError::into_inner);
        if cache.len() >= RELIST_CACHE_LIMIT {
            cache.clear();
        }
        cache.insert(index, identity);
        self.has_relisted.store(true, Ordering::Release);
    }

    fn relist_beneath(
        &self,
        index: u32,
        base_dir: &Path,
        expected_root: Option<(u64, u64)>,
        relative: &str,
    ) -> Option<File> {
        let (opened, identity, root) = place::open_beneath(base_dir, relative).ok()?;
        if expected_root.is_some_and(|listed| listed != root) {
            return None;
        }
        self.record_relist(index, identity);
        Some(opened)
    }

    #[allow(clippy::too_many_arguments, reason = "forwards catalog entry fields cleanly")]
    fn read_disk_file(
        &self,
        index: u32,
        rec: &DiskRecord,
        base_dir: &Path,
        expected_root: Option<(u64, u64)>,
        relative: &str,
        offset: u64,
        len: u32,
        whole: bool,
    ) -> Part {
        let full_path = base_dir.join(relative);
        let capped = len.min(wire::MAX_READ);
        for _ in 0..STABLE_TRIES {
            let id = self.identity_of(index, rec);
            let Some(opened) = local::open_listed(&full_path, id)
                .ok()
                .or_else(|| self.relist_beneath(index, base_dir, expected_root, relative))
            else {
                return Part::status(wire::FAILED);
            };
            let Ok(before) = opened.metadata() else {
                return Part::status(wire::FAILED);
            };
            let Some(bytes) = read_range(&opened, before.len(), offset, capped) else {
                return Part::status(wire::FAILED);
            };
            let Ok(after) = opened.metadata() else {
                return Part::status(wire::FAILED);
            };
            if (after.len(), mtime_ns(&after)) != (before.len(), mtime_ns(&before)) {
                continue;
            }
            if (before.len(), mtime_ns(&before)) == (rec.size, rec.mtime_ns) {
                return Part::ok(bytes);
            }
            let stat = wire::Restat {
                size: before.len(),
                mtime_ns: mtime_ns(&before),
                mode: local::permissions_of(before.mode()),
            };
            let mut part = Part::restated(stat, &bytes);
            if whole && stat.size > u64::from(wire::MAX_READ) {
                part.keep_stat_only();
            }
            return part;
        }
        Part::status(wire::FAILED)
    }

    fn read_index(&self, index: u32, offset: u64, len: u32, whole: bool) -> Part {
        let rec = match self.read_record(index) {
            Ok(Some(rec)) => rec,
            Ok(None) => return Part::status(wire::REFUSED),
            Err(_) => return Part::status(wire::FAILED),
        };
        if rec.serve_kind == SERVE_NONE {
            return Part::status(wire::REFUSED);
        }
        if whole && rec.size > u64::from(wire::MAX_READ) {
            return Part::status(wire::FAILED);
        }
        match rec.serve_kind {
            SERVE_MADE => {
                let Ok((made_off, made_len)) = self.read_extra(rec.extra) else {
                    return Part::status(wire::FAILED);
                };
                let start = offset.min(made_len);
                let avail = made_len.saturating_sub(start);
                let want = u64::from(len.min(wire::MAX_READ)).min(avail);
                let Ok(want_usize) = usize::try_from(want) else {
                    return Part::status(wire::FAILED);
                };
                let mut bytes = vec![0u8; want_usize];
                if want_usize > 0
                    && read_exact_at(&self.made_bytes, &mut bytes, made_off.saturating_add(start))
                        .is_err()
                {
                    return Part::status(wire::FAILED);
                }
                Part::ok(bytes)
            }
            SERVE_ROOT => {
                let Ok(relative) = self.path_of(index) else {
                    return Part::status(wire::FAILED);
                };
                self.read_disk_file(
                    index,
                    &rec,
                    &self.root,
                    self.root_identity,
                    &relative,
                    offset,
                    len,
                    whole,
                )
            }
            SERVE_ALT => {
                let Ok((head, sub_off)) = self.read_extra(rec.extra) else {
                    return Part::status(wire::FAILED);
                };
                let root_id = (head >> 32) as usize;
                let sub_len = (head & 0xffff_ffff) as usize;
                let Some(alt_root) = self.alt_roots.get(root_id) else {
                    return Part::status(wire::FAILED);
                };
                let expected_root = self.alt_root_identities.get(root_id).copied().flatten();
                let Ok(sub_path) = self.read_string(sub_off, sub_len) else {
                    return Part::status(wire::FAILED);
                };
                self.read_disk_file(
                    index,
                    &rec,
                    alt_root,
                    expected_root,
                    &sub_path,
                    offset,
                    len,
                    whole,
                )
            }
            _ => Part::status(wire::REFUSED),
        }
    }
}

impl Source for Catalog {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        self.read_index(entry, offset, len, false)
    }

    fn whole(&self, entry: u32) -> Part {
        self.read_index(entry, 0, wire::MAX_READ, true)
    }
}

impl EntrySource for Catalog {
    fn len(&self) -> usize {
        self.len()
    }

    fn entry(&self, index: u32) -> anyhow::Result<Option<Entry>> {
        Ok(Catalog::entry(self, index)?)
    }
}

fn copy_fd_to(file: &File, dest: &Path) -> io::Result<()> {
    let mut out = BufWriter::with_capacity(256 * 1024, File::create(dest)?);
    let mut buf = vec![0u8; 256 * 1024];
    let mut offset = 0u64;
    loop {
        match file.read_at(&mut buf, offset) {
            Ok(0) => break,
            Ok(n) => {
                if let Some(slice) = buf.get(..n) {
                    out.write_all(slice)?;
                }
                offset = offset.saturating_add(n as u64);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    out.flush()
}

fn read_exact_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> io::Result<()> {
    while !buf.is_empty() {
        match file.read_at(buf, offset) {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "unexpected EOF reading catalog",
                ));
            }
            Ok(n) => {
                let Some(rest) = buf.get_mut(n..) else {
                    return Err(io::Error::other("short read slice"));
                };
                buf = rest;
                offset = offset.saturating_add(n as u64);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "project_catalog_tests.rs"]
mod tests;
