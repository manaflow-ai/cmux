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
        let mut buf = [0u8; RECORD_BYTES];
        put_u32(&mut buf, 0, self.parent);
        put_u32(&mut buf, 4, self.first_child);
        put_u32(&mut buf, 8, self.children);
        put_u32(&mut buf, 12, self.mode);
        put_u64(&mut buf, 16, self.size);
        put_i64(&mut buf, 24, self.mtime_ns);
        put_u64(&mut buf, 32, self.ino);
        put_u64(&mut buf, 40, self.name_off);
        put_u16(&mut buf, 48, self.name_len);
        if let Some(slot) = buf.get_mut(50) {
            *slot = self.manifest_kind;
        }
        if let Some(slot) = buf.get_mut(51) {
            *slot = self.serve_kind;
        }
        put_u16(&mut buf, 52, self.dev_idx);
        put_u16(&mut buf, 54, self.flags);
        put_u64(&mut buf, 56, self.extra);
        buf
    }

    fn decode(buf: &[u8; RECORD_BYTES]) -> Option<Self> {
        Some(Self {
            parent: get_u32(buf, 0)?,
            first_child: get_u32(buf, 4)?,
            children: get_u32(buf, 8)?,
            mode: get_u32(buf, 12)?,
            size: get_u64(buf, 16)?,
            mtime_ns: get_i64(buf, 24)?,
            ino: get_u64(buf, 32)?,
            name_off: get_u64(buf, 40)?,
            name_len: get_u16(buf, 48)?,
            manifest_kind: *buf.get(50)?,
            serve_kind: *buf.get(51)?,
            dev_idx: get_u16(buf, 52)?,
            flags: get_u16(buf, 54)?,
            extra: get_u64(buf, 56)?,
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
        put_u64(&mut buf, 0, a);
        put_u64(&mut buf, 8, b);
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

    fn read_extra(&self, idx: u64) -> io::Result<(u64, u64)> {
        let mut buf = [0u8; EXTRA_BYTES];
        read_exact_at(&self.extras, &mut buf, idx.saturating_mul(EXTRA_BYTES as u64))?;
        let a = get_u64(&buf, 0)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short extra record"))?;
        let b = get_u64(&buf, 8)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "short extra record"))?;
        Ok((a, b))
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
        let folder = self.read_record(parent).ok()??;
        if folder.manifest_kind != KIND_DIR || folder.children == 0 {
            return None;
        }
        let mut lo = 0u32;
        let mut hi = folder.children;
        while lo < hi {
            let mid = lo.saturating_add(hi.saturating_sub(lo) / 2);
            let child_idx = folder.first_child.checked_add(mid)?;
            let child = self.read_record(child_idx).ok()??;
            let name = self.read_string(child.name_off, usize::from(child.name_len)).ok()?;
            match name.as_str().cmp(target) {
                std::cmp::Ordering::Equal => return Some(child_idx),
                std::cmp::Ordering::Less => lo = mid.saturating_add(1),
                std::cmp::Ordering::Greater => hi = mid,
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
        let name = self.read_string(rec.name_off, usize::from(rec.name_len))?;
        if rec.parent == ROOT {
            return Ok(name);
        }
        let parent_path = self.dir_path(rec.parent)?;
        if parent_path.is_empty() { Ok(name) } else { Ok(format!("{parent_path}/{name}")) }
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
        let mut parts = Vec::new();
        let mut at = dir_index;
        let mut prefix = String::new();
        while at != ROOT {
            if let Some(hit) =
                self.dir_cache.read().unwrap_or_else(PoisonError::into_inner).get(&at).cloned()
            {
                prefix = hit;
                break;
            }
            let Some(rec) = self.read_record(at)? else { break };
            parts.push(self.read_string(rec.name_off, usize::from(rec.name_len))?);
            at = rec.parent;
        }
        parts.reverse();
        let mut full = prefix;
        for part in parts {
            if !full.is_empty() {
                full.push('/');
            }
            full.push_str(&part);
        }
        let mut cache = self.dir_cache.write().unwrap_or_else(PoisonError::into_inner);
        if cache.len() >= DIR_CACHE_LIMIT {
            cache.clear();
        }
        cache.insert(dir_index, full.clone());
        Ok(full)
    }

    fn identity_of(&self, index: u32, rec: &DiskRecord) -> Option<(u64, u64)> {
        if let Some(&updated) =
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

fn put_u16(buf: &mut [u8], off: usize, value: u16) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(2)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn put_u32(buf: &mut [u8], off: usize, value: u32) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(4)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn put_u64(buf: &mut [u8], off: usize, value: u64) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(8)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn put_i64(buf: &mut [u8], off: usize, value: i64) {
    if let Some(dst) = buf.get_mut(off..off.saturating_add(8)) {
        dst.copy_from_slice(&value.to_le_bytes());
    }
}

fn get_u16(buf: &[u8], off: usize) -> Option<u16> {
    buf.get(off..off.saturating_add(2)).and_then(|s| s.try_into().ok()).map(u16::from_le_bytes)
}

fn get_u32(buf: &[u8], off: usize) -> Option<u32> {
    buf.get(off..off.saturating_add(4)).and_then(|s| s.try_into().ok()).map(u32::from_le_bytes)
}

fn get_u64(buf: &[u8], off: usize) -> Option<u64> {
    buf.get(off..off.saturating_add(8)).and_then(|s| s.try_into().ok()).map(u64::from_le_bytes)
}

fn get_i64(buf: &[u8], off: usize) -> Option<i64> {
    buf.get(off..off.saturating_add(8)).and_then(|s| s.try_into().ok()).map(i64::from_le_bytes)
}
